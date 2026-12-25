// TEST CURRENCIES (tEUR / tUSD / tRON) carried on tiny amounts of XNO. TEST ONLY: they are worth nothing.
//
// THE CARRIER. A payment is an ordinary Nano send whose raw amount spells out what it means:
//
//     raw = cents * 10^24  +  tail,      tail < 10^24,   tail mod 1000 = ISO 4217 code (978, 840, 946)
//
// so EUR 1.00 rides on 0.0001 XNO. The tail above the last three digits is spare change with no meaning;
// it exists because raw amounts ADD on Nano, so splitting a balance needs a few raw left for each tag.
//
// THE RULE. The digits are a CLAIM, never proof: anyone can send an amount ending in 978. A payment
// is worth something only when its money can be followed back to the issuer:
//
//   * a tagged send BY THE ISSUER creates that many cents;
//   * a tagged send by anyone else counts only if that account held at least that many cents, by this
//     same rule, at that exact block of its chain. It then moves them. Otherwise it is worth zero;
//   * a receive credits exactly what the send it points at was worth;
//   * anything received by the issuer is redeemed, i.e. destroyed.
//
// Block hashes only point backwards, so this always ends, and every client reaches the same answer.
//
// WHO IS TRUSTED. No single server. Every block is re-hashed here and every counted payment's signature
// is checked, so a lying node cannot invent money or alter an amount. What a node could still do is show
// a payment the network never settled, so an incoming payment also needs several independent nodes to
// call it confirmed. When something cannot be checked we throw [Unverifiable]; we never guess.
//
// This does NOT protect against a stolen issuer key. Whoever holds that key can create money.
//
// Pure Dart (no Flutter) because bin/issuer.dart runs the same rule: one implementation, not two.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:nanodart/nanodart.dart';
import 'crypto/ed25519_blake2b.dart' as ed;
import 'ledger_discovery.dart' show LedgerDiscovery;
import 'wallet.dart';

/// The one account allowed to create test money. Set at build time; empty = the feature is off:
///   flutter build apk --dart-define=PUNTE_TEST_ISSUER=nano_...
const String kTestIssuer = String.fromEnvironment('PUNTE_TEST_ISSUER');

class TestCurrency {
  final int code; // ISO 4217 numeric
  final String symbol;
  final String name;
  const TestCurrency(this.code, this.symbol, this.name);

  static const eur = TestCurrency(978, 'tEUR', 'Test euro');
  static const usd = TestCurrency(840, 'tUSD', 'Test US dollar');
  static const ron = TestCurrency(946, 'tRON', 'Test Romanian leu');
  static const all = [eur, usd, ron];

  static TestCurrency? byCode(int code) {
    for (final c in all) {
      if (c.code == code) return c;
    }
    return null;
  }

  static TestCurrency? bySymbol(String s) {
    for (final c in all) {
      if (c.symbol.toLowerCase() == s.toLowerCase()) return c;
    }
    return null;
  }
}

/// Something needed for the check was missing or inconsistent. Not "worth zero": "don't know".
class Unverifiable implements Exception {
  final String why;
  Unverifiable(this.why);
  @override
  String toString() => why;
}

/// A payment refused before anything was signed.
class PaymentRefused implements Exception {
  final String why;
  PaymentRefused(this.why);
  @override
  String toString() => why;
}

// ---- amounts ----------------------------------------------------------------------------------------

final BigInt centRaw = BigInt.from(10).pow(24);
final BigInt _thousand = BigInt.from(1000);
final BigInt _mintSpare = BigInt.from(10).pow(23);
const int maxCents = 100000000000; // 1 billion units: far above any test, far below int precision limits

/// What a raw amount CLAIMS to be in currency [c]: whole cents, or 0 when it is not a claim at all.
int claimedCents(BigInt raw, TestCurrency c) {
  if (raw <= BigInt.zero || (raw % _thousand).toInt() != c.code) return 0;
  final cents = raw ~/ centRaw;
  return cents > BigInt.from(maxCents) ? 0 : cents.toInt();
}

/// The raw amount for a payment of [cents] out of an account holding [heldCents] on [heldRaw].
/// Spare raw is handed on in proportion, so neither side runs out of digits to tag with.
BigInt paymentRaw(int cents, TestCurrency c, {required int heldCents, required BigInt heldRaw}) {
  final base = BigInt.from(cents) * centRaw;
  final code = BigInt.from(c.code);
  final spare = heldRaw - BigInt.from(heldCents) * centRaw;
  if (spare < code) {
    throw PaymentRefused('This ${c.symbol} account has no spare XNO left to label a payment. '
        'Send 0.000001 XNO to it from your main wallet.');
  }
  var tail = cents == heldCents ? spare : spare * BigInt.from(cents) ~/ BigInt.from(heldCents);
  if (tail >= centRaw) tail = centRaw - BigInt.one;
  tail = tail - tail % _thousand + code;
  if (tail > spare || tail >= centRaw) tail -= _thousand;
  if (tail < code) tail = code;
  return base + tail;
}

BigInt mintRaw(int cents, TestCurrency c) =>
    BigInt.from(cents) * centRaw + _mintSpare + BigInt.from(c.code);

String formatCents(int cents) => '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';

/// "12", "12.5", "12,50" -> cents. Null for anything else, including more than two decimals: rounding
/// what somebody typed into a payment field is not ours to do.
int? parseCents(String s) {
  final m = RegExp(r'^(\d{1,9})(?:[.,](\d{1,2}))?$').firstMatch(s.trim());
  if (m == null) return null;
  final v = int.parse(m.group(1)!) * 100 + int.parse((m.group(2) ?? '').padRight(2, '0'));
  return v > 0 && v <= maxCents ? v : null;
}

// ---- payment codes ----------------------------------------------------------------------------------
// Each currency has its own account, so a bare address does not say which currency it is for. Sending
// tEUR to a tRON address would strand it; the code carries the currency and the sender's app checks it.

bool validAddress(String a) {
  try {
    return RegExp(r'^nano_[13][13456789abcdefghijkmnopqrstuwxyz]{59}$').hasMatch(a) &&
        NanoAccounts.createAccount(NanoAccountType.NANO, NanoAccounts.extractPublicKey(a)) == a;
  } catch (_) {
    return false;
  }
}

String payCode(TestCurrency c, String address) => 'punte-test:${c.code}:$address';

({TestCurrency currency, String address})? parsePayCode(String s) {
  final p = s.trim().split(':');
  if (p.length != 3 || p[0] != 'punte-test') return null;
  final c = TestCurrency.byCode(int.tryParse(p[1]) ?? -1);
  return c == null || !validAddress(p[2]) ? null : (currency: c, address: p[2]);
}

// ---- ledger -----------------------------------------------------------------------------------------

final String zeroHash = '0' * 64;

/// One Nano state block. [hash] is always computed from the contents, never taken from a node.
class LedgerBlock {
  final String account, pub, previous, representative, link, signature;
  final BigInt balance;
  late final String hash;

  LedgerBlock._(this.account, this.pub, this.previous, this.representative, this.balance, this.link,
      this.signature) {
    hash = NanoBlocks.computeStateHash(
            NanoAccountType.NANO, account, previous, representative, balance, link)
        .toUpperCase();
  }

  static final _hex64 = RegExp(r'^[0-9A-F]{64}$');
  static final _max = BigInt.one << 128;

  /// Null unless every field has exactly the right shape. Lengths matter: the hash is over the plain
  /// concatenation, so a short field next to a long one could otherwise spell the same bytes.
  static LedgerBlock? parse(Map<String, dynamic> j) {
    try {
      if ('${j['type']}' != 'state') return null;
      String addr(Object? v) => '$v'.replaceFirst(RegExp('^xrb_'), 'nano_');
      final account = addr(j['account']), rep = addr(j['representative']);
      final prev = '${j['previous']}'.toUpperCase().padLeft(64, '0');
      final link = '${j['link']}'.toUpperCase();
      final bal = BigInt.parse('${j['balance']}');
      if (!validAddress(account) || !validAddress(rep)) return null;
      if (!_hex64.hasMatch(prev) || !_hex64.hasMatch(link)) return null;
      if (bal < BigInt.zero || bal >= _max) return null;
      return LedgerBlock._(account, NanoAccounts.extractPublicKey(account).toUpperCase(), prev, rep, bal,
          link, '${j['signature']}');
    } catch (_) {
      return null;
    }
  }

  // Network upgrade blocks are signed by Nano itself, not by the account. They move no money.
  bool get isEpoch => link.startsWith('65706F636820'); // "epoch "

  bool signedByOwner() {
    try {
      return ed.verifyDetached(_bytes(hash), _bytes(signature), _bytes(pub));
    } catch (_) {
      return false;
    }
  }

  static Uint8List _bytes(String h) => NanoHelpers.hexToBytes(h);
}

abstract class LedgerSource {
  Future<LedgerBlock?> block(String hash);

  /// Null = the account has never been opened. Throws [Unverifiable] when nobody could say.
  Future<String?> frontier(String account);

  /// Unclaimed sends to [account]: hash -> sender, largest first.
  Future<Map<String, String>> receivables(String account);

  /// How many independent nodes say this block is settled for good.
  Future<int> confirmations(String hash);

  /// Optional speed-up: load a run of blocks ending at [head].
  Future<void> prefetch(String head) async {}
}

class _Budget {
  int left;
  _Budget(this.left);
}

/// THE RULE from the top of this file.
class CurrencyLedger {
  final LedgerSource src;
  final String issuer;

  /// Most blocks one question may load, so nobody can hang the app with an endless history.
  final int maxBlocks;
  final int minConfirmations;

  CurrencyLedger(this.src, this.issuer, {this.maxBlocks = 5000, this.minConfirmations = 2}) {
    if (!validAddress(issuer)) throw ArgumentError('invalid issuer address');
  }

  // Safe to keep: a hash fixes its whole past, so these answers can never change.
  final Map<String, LedgerBlock> _blocks = {};
  final Map<String, int> _held = {}; // "code:hash" -> cents held right after that block
  final Map<String, int> _worth = {}; // "code:hash" -> cents that send really moved

  void remember(LedgerBlock b) => _blocks[b.hash] = b;

  Future<LedgerBlock> _load(String hash, _Budget budget) async {
    final hit = _blocks[hash];
    if (hit != null) return hit;
    if (budget.left-- <= 0) throw Unverifiable('This history is too long to check.');
    final b = await src.block(hash);
    if (b == null || b.hash != hash) throw Unverifiable('A block could not be read from the ledger.');
    return _blocks[hash] = b;
  }

  /// Cents of [c] held by [owner], whose newest block is [head]. The head's signature covers its past.
  /// [owner] is checked: a node could otherwise answer with a richer account's block.
  Future<int> heldAt(TestCurrency c, String head, {required String owner}) async {
    final budget = _Budget(maxBlocks);
    var top = await _load(head, budget);
    if (top.account != owner) throw Unverifiable('A node answered for the wrong account.');
    while (top.isEpoch && top.previous != zeroHash) {
      top = await _load(top.previous, budget);
    }
    if (!top.isEpoch && !top.signedByOwner()) throw Unverifiable('A block has a false signature.');
    return _heldAt(c, head, budget);
  }

  /// Raw XNO balance at [head]. Call after [heldAt], which has checked the block.
  Future<BigInt> rawAt(String head) async => (await _load(head, _Budget(1))).balance;

  /// What the send [hash] to [to] is really worth in [c]. 0 = a false claim. Does not check settlement.
  Future<int> worthOf(TestCurrency c, String hash, {required String to}) async {
    final budget = _Budget(maxBlocks);
    final b = await _load(hash, budget);
    if (b.link != NanoAccounts.extractPublicKey(to).toUpperCase()) return 0;
    return _worthOf(c, hash, budget);
  }

  Future<bool> settled(String hash) async => await src.confirmations(hash) >= minConfirmations;

  Future<int> _worthOf(TestCurrency c, String hash, _Budget budget) async {
    final key = '${c.code}:$hash';
    final hit = _worth[key];
    if (hit != null) return hit;
    final b = await _load(hash, budget);
    if (b.previous == zeroHash) return _worth[key] = 0; // an account's first block can't be a send
    final prev = await _load(b.previous, budget);
    if (prev.account != b.account) throw Unverifiable('A chain jumps between accounts.');
    final cents = claimedCents(prev.balance - b.balance, c); // a receive gives a negative amount: 0
    if (cents == 0) return _worth[key] = 0;
    if (!b.signedByOwner()) throw Unverifiable('A block has a false signature.');
    if (b.account == issuer) return _worth[key] = cents;
    final had = await _heldAt(c, b.previous, budget);
    return _worth[key] = had >= cents ? cents : 0;
  }

  Future<int> _heldAt(TestCurrency c, String head, _Budget budget) async {
    // back to the newest block already worked out, or to the start of the account…
    final todo = <LedgerBlock>[];
    var cur = head;
    while (cur != zeroHash && !_held.containsKey('${c.code}:$cur')) {
      if (!_blocks.containsKey(cur)) await src.prefetch(cur);
      final b = await _load(cur, budget);
      if (todo.isNotEmpty && b.account != todo.first.account) {
        throw Unverifiable('A chain jumps between accounts.');
      }
      todo.add(b);
      cur = b.previous;
    }
    var held = _held['${c.code}:$cur'] ?? 0;
    var raw = cur == zeroHash ? BigInt.zero : (await _load(cur, budget)).balance;
    // …then forward again, applying the rule block by block
    for (final b in todo.reversed) {
      final delta = b.balance - raw;
      raw = b.balance;
      if (b.account == issuer) {
        // the issuer never holds: what it sends is created, what it receives is destroyed
      } else if (delta < BigInt.zero) {
        final cents = claimedCents(-delta, c);
        if (cents > 0 && held >= cents) held -= cents; // an unfunded claim moves nothing
      } else if (claimedCents(delta, c) > 0) {
        final from = await _load(b.link, budget);
        if (from.link != b.pub) throw Unverifiable('A receive points at somebody else’s payment.');
        final before =
            from.previous == zeroHash ? BigInt.zero : (await _load(from.previous, budget)).balance;
        if (before - from.balance != delta) throw Unverifiable('A receive does not match its payment.');
        held += await _worthOf(c, b.link, budget);
      }
      _held['${c.code}:${b.hash}'] = held;
    }
    return held;
  }
}

// ---- the wallet side --------------------------------------------------------------------------------

/// Adds proof-of-work and broadcasts a signed block: Api.blockProcess in the app.
typedef Broadcast = Future<Map<String, dynamic>?> Function(Map<String, dynamic> block, String subtype);

/// Sees a payment after it is signed and BEFORE it is broadcast, so it can be written down first.
typedef OnSigned = Future<void> Function(Map<String, dynamic> block, String hash);

/// What became of a block we signed. [dead] = another block took its place for good; it can never land.
enum Fate { landed, waiting, dead }

class IncomingPayment {
  final String hash;
  final String from;
  final int cents;
  final bool settled;
  IncomingPayment(this.hash, this.from, this.cents, this.settled);
}

class Incoming {
  final List<IncomingPayment> real = [];

  /// Labelled with this currency, but no issuer money behind it. Left untouched on the ledger.
  int fake = 0;

  /// Could not be checked right now. Not accepted; tried again next time.
  int unchecked = 0;
}

/// Block building for one account, shared by wallets and the issuer.
class _Chain {
  final NanoWallet w;
  final CurrencyLedger ledger;
  final Broadcast broadcast;
  _Chain(this.w, this.ledger, this.broadcast);

  // Nodes lag a moment behind a block we just sent. Building on their old frontier would fork.
  String? _mine;
  DateTime _mineAt = DateTime(0);
  Future<void> _busy = Future.value();

  /// One operation at a time: two built on the same frontier would fork each other.
  Future<T> locked<T>(Future<T> Function() op) {
    final r = _busy.then((_) => op());
    _busy = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<String?> head() async {
    final theirs = await ledger.src.frontier(w.account);
    final mine = _mine;
    if (mine == null || DateTime.now().difference(_mineAt) > const Duration(minutes: 2)) return theirs;
    var cur = mine;
    for (var i = 0; i < 50; i++) {
      if (cur == (theirs ?? zeroHash)) return mine; // theirs is simply behind ours
      if (cur == zeroHash) break;
      cur = (await ledger._load(cur, _Budget(1))).previous;
    }
    return theirs;
  }

  Future<String> _append(String? head, BigInt balance, String link, String subtype,
      [OnSigned? onSigned]) async {
    final rep = head == null ? w.account : (await ledger._load(head, _Budget(1))).representative;
    final signed = w.signStateBlock(
        previous: head ?? zeroHash, representative: rep, balance: balance, link: link);
    final b = LedgerBlock.parse(signed)!;
    if (onSigned != null) await onSigned(signed, b.hash);
    return _publish(signed, b, subtype);
  }

  Future<String> _publish(Map<String, dynamic> signed, LedgerBlock b, String subtype) async {
    final r = await broadcast(signed, subtype);
    if (r?['ok'] != true) throw PaymentRefused('The network refused it: ${r?['error'] ?? 'no answer'}');
    ledger.remember(b);
    _mine = b.hash;
    _mineAt = DateTime.now();
    return b.hash;
  }

  Future<String> pay(String? head, BigInt raw, String to, [OnSigned? onSigned]) async {
    final have = head == null ? BigInt.zero : await ledger.rawAt(head);
    if (raw <= BigInt.zero || have < raw) throw PaymentRefused('Not enough XNO in this account.');
    return _append(head, have - raw, w.pubOf(to), 'send', onSigned);
  }

  Future<void> claim(String hash) async {
    final b = await ledger._load(hash, _Budget(1));
    if (b.link != w.pub.toUpperCase()) throw Unverifiable('That payment is for somebody else.');
    final amount = (await ledger._load(b.previous, _Budget(1))).balance - b.balance;
    if (amount <= BigInt.zero) throw Unverifiable('That block is not a payment.');
    final h = await head();
    final have = h == null ? BigInt.zero : await ledger.rawAt(h);
    await _append(h, have + amount, hash, h == null ? 'open' : 'receive');
  }

  /// Null = plain XNO, not a payment in [c]. Zero cents = a false claim.
  Future<IncomingPayment?> inspect(TestCurrency c, String hash) async {
    final b = await ledger._load(hash, _Budget(1));
    if (b.previous == zeroHash) return null;
    final before = await ledger._load(b.previous, _Budget(1));
    if (claimedCents(before.balance - b.balance, c) == 0) return null;
    final cents = await ledger.worthOf(c, hash, to: w.account);
    return IncomingPayment(hash, b.account, cents, cents > 0 && await ledger.settled(hash));
  }

  Future<Incoming> scan(TestCurrency c) async {
    final out = Incoming();
    for (final hash in (await ledger.src.receivables(w.account)).keys) {
      try {
        final p = await inspect(c, hash);
        if (p == null) continue;
        p.cents == 0 ? out.fake++ : out.real.add(p);
      } on Unverifiable {
        out.unchecked++;
      }
    }
    return out;
  }

  // Everything this account has already received, kept up to date by reading only what is new.
  final Set<String> _received = {};
  String _receivedUpTo = zeroHash;

  Future<bool> hasReceived(String payment) async {
    final top = await head() ?? zeroHash;
    final found = <String>{};
    var cur = top;
    while (cur != zeroHash && cur != _receivedUpTo) {
      if (!ledger._blocks.containsKey(cur)) await ledger.src.prefetch(cur);
      final b = await ledger._load(cur, _Budget(1));
      if (b.account != w.account) throw Unverifiable('A node answered for the wrong account.');
      found.add(b.link);
      cur = b.previous;
    }
    // a node that is behind us walks to the start without meeting our mark: still true, just more reading
    _received.addAll(found);
    if (cur == _receivedUpTo) _receivedUpTo = top;
    return _received.contains(payment);
  }

  Future<Fate> fate(Map<String, dynamic> signed) async {
    final ours = LedgerBlock.parse(signed)!;
    var cur = await ledger.src.frontier(w.account) ?? zeroHash;
    for (var i = 0; i < 500 && cur != zeroHash; i++) {
      if (cur == ours.hash) return Fate.landed;
      final b = await ledger._load(cur, _Budget(1));
      if (b.previous == ours.previous) {
        // only this key can sign a rival block, so a lying node cannot talk us into paying again
        final rival = b.account == w.account && b.signedByOwner() && await ledger.settled(cur);
        return rival ? Fate.dead : Fate.waiting;
      }
      cur = b.previous;
    }
    return Fate.waiting;
  }
}

class CurrencyWallet {
  final NanoWallet main;
  final CurrencyLedger ledger;
  final Broadcast broadcast;
  CurrencyWallet(this.main, this.ledger, this.broadcast);

  final Map<int, _Chain> _chains = {};
  _Chain _chain(TestCurrency c) =>
      _chains.putIfAbsent(c.code, () => _Chain(main.currencyWallet(c.code), ledger, broadcast));

  String address(TestCurrency c) => _chain(c).w.account;
  String receiveCode(TestCurrency c) => payCode(c, address(c));

  Future<int> balance(TestCurrency c) async {
    final h = await _chain(c).head();
    return h == null ? 0 : ledger.heldAt(c, h, owner: address(c));
  }

  /// Accept every settled payment that traces to the issuer. False ones are never touched, so they
  /// cannot get into this account's history. Returns what was found.
  Future<Incoming> receive(TestCurrency c) {
    final ch = _chain(c);
    return ch.locked(() async {
      final found = await ch.scan(c);
      for (final p in found.real) {
        if (p.settled) await ch.claim(p.hash);
      }
      await _claimTopUps(ch);
      return found;
    });
  }

  // Plain XNO from this wallet's OWN main account is a top-up of spare raw. Nobody else's is taken.
  Future<void> _claimTopUps(_Chain ch) async {
    for (final e in (await ledger.src.receivables(ch.w.account)).entries) {
      if (e.value != main.account) continue;
      try {
        final b = await ledger._load(e.key, _Budget(1));
        final amount = (await ledger._load(b.previous, _Budget(1))).balance - b.balance;
        if (b.account != main.account || amount % _thousand != BigInt.zero) continue;
        if (await ledger.settled(e.key)) await ch.claim(e.key);
      } on Unverifiable {
        continue;
      }
    }
  }

  Future<String> send(String code, TestCurrency c, int cents) {
    final to = parsePayCode(code);
    if (to == null) throw PaymentRefused('That is not a valid test payment code.');
    if (to.currency.code != c.code) {
      throw PaymentRefused('That code is for ${to.currency.symbol}, not ${c.symbol}.');
    }
    return payTo(c, to.address, cents);
  }

  Future<String> payTo(TestCurrency c, String to, int cents, {OnSigned? onSigned}) {
    if (!validAddress(to)) throw PaymentRefused('That is not a valid address.');
    if (to == address(c)) throw PaymentRefused('That is your own code.');
    if (cents <= 0 || cents > maxCents) throw PaymentRefused('Enter an amount.');
    final ch = _chain(c);
    return ch.locked(() async {
      final h = await ch.head();
      final held = h == null ? 0 : await ledger.heldAt(c, h, owner: address(c));
      if (h == null || held < cents) {
        throw PaymentRefused('You have ${formatCents(held)} ${c.symbol}.');
      }
      final raw = paymentRaw(cents, c, heldCents: held, heldRaw: await ledger.rawAt(h));
      return ch.pay(h, raw, to, onSigned);
    });
  }

  // The pieces the exchange (exchange_server.dart) needs one at a time, where a wallet does them in one go.

  Future<Incoming> incoming(TestCurrency c) => _chain(c).scan(c);
  Future<IncomingPayment?> inspect(TestCurrency c, String hash) => _chain(c).inspect(c, hash);
  Future<bool> hasReceived(TestCurrency c, String hash) => _chain(c).hasReceived(hash);
  Future<Fate> fate(TestCurrency c, Map<String, dynamic> signed) => _chain(c).fate(signed);

  Future<void> accept(TestCurrency c, IncomingPayment p) {
    if (!p.settled) throw PaymentRefused('That payment is not settled yet.');
    return _chain(c).locked(() => _chain(c).claim(p.hash));
  }

  /// Send the very same signed block again. Harmless if it already landed: one hash, one payment.
  Future<void> rebroadcast(TestCurrency c, Map<String, dynamic> signed) =>
      _chain(c).locked(() => _chain(c)._publish(signed, LedgerBlock.parse(signed)!, 'send'));
}

/// The issuer's desk. Its key belongs on the issuer's own computer (bin/issuer.dart), never in the app.
class Issuer {
  final NanoWallet key;
  final CurrencyLedger ledger;
  final _Chain _ch;
  Issuer(this.key, this.ledger, Broadcast broadcast) : _ch = _Chain(key, ledger, broadcast) {
    if (key.account != ledger.issuer) throw ArgumentError('this key is not the issuer');
  }

  Future<String> mint(String code, int cents) {
    final to = parsePayCode(code);
    if (to == null) throw PaymentRefused('That is not a valid test payment code.');
    if (to.address == key.account) throw PaymentRefused('The issuer cannot pay itself.');
    if (cents <= 0 || cents > maxCents) throw PaymentRefused('Enter an amount.');
    return _ch.locked(() async => _ch.pay(await _ch.head(), mintRaw(cents, to.currency), to.address));
  }

  /// Claim plain XNO sent here to carry payments. Anything labelled as a currency is left for
  /// [redemptions], where it is checked. Returns the raw amount claimed.
  Future<BigInt> claimFunding() => _ch.locked(() async {
        var total = BigInt.zero;
        for (final hash in (await ledger.src.receivables(key.account)).keys) {
          final b = await ledger._load(hash, _Budget(1));
          final amount = (await ledger._load(b.previous, _Budget(1))).balance - b.balance;
          if (TestCurrency.all.any((c) => claimedCents(amount, c) > 0)) continue;
          if (!await ledger.settled(hash)) continue;
          await _ch.claim(hash);
          total += amount;
        }
        return total;
      });

  Future<Incoming> redemptions(TestCurrency c) => _ch.scan(c);

  Future<void> accept(IncomingPayment p) {
    if (!p.settled) throw PaymentRefused('That payment is not settled yet.');
    return _ch.locked(() => _ch.claim(p.hash));
  }

  /// Everything ever created and destroyed, read back from the ledger rather than from any own records.
  Future<({int minted, int redeemed})> supply(TestCurrency c) async {
    var minted = 0, redeemed = 0;
    final budget = _Budget(100000);
    var cur = await _ch.head() ?? zeroHash;
    while (cur != zeroHash) {
      if (!ledger._blocks.containsKey(cur)) await ledger.src.prefetch(cur);
      final b = await ledger._load(cur, budget);
      final before =
          b.previous == zeroHash ? BigInt.zero : (await ledger._load(b.previous, budget)).balance;
      final delta = b.balance - before;
      if (delta < BigInt.zero) {
        minted += claimedCents(-delta, c);
      } else if (claimedCents(delta, c) > 0) {
        redeemed += await ledger._worthOf(c, b.link, budget);
      }
      cur = b.previous;
    }
    return (minted: minted, redeemed: redeemed);
  }
}

// ---- the real ledger, over public Nano nodes --------------------------------------------------------

class RpcLedger extends LedgerSource {
  final List<String> rpcs;
  final http.Client _http;
  RpcLedger({List<String>? rpcs, http.Client? client})
      : rpcs = rpcs ?? LedgerDiscovery.publicRpcs,
        _http = client ?? http.Client();

  final Map<String, LedgerBlock> _ahead = {};
  bool _canPrefetch = true;

  Future<Map<String, dynamic>?> _ask(String url, Map<String, dynamic> body) async {
    try {
      final r = await _http
          .post(Uri.parse(url),
              headers: const {'content-type': 'application/json', 'user-agent': 'xchat/ledger-discovery'},
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 8));
      final d = jsonDecode(r.body);
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<LedgerBlock?> block(String hash) async {
    final ready = _ahead.remove(hash);
    if (ready != null) return ready;
    for (final url in rpcs) {
      final d = await _ask(url, {'action': 'block_info', 'json_block': 'true', 'hash': hash});
      final c = d?['contents'];
      final b = c is Map<String, dynamic> ? LedgerBlock.parse(c) : null;
      if (b != null && b.hash == hash) return b; // a wrong answer is skipped, not believed
    }
    return null;
  }

  @override
  Future<String?> frontier(String account) async {
    var unopened = false;
    for (final url in rpcs) {
      final d = await _ask(url, {'action': 'account_info', 'account': account});
      final f = d?['frontier'];
      if (f is String && RegExp(r'^[0-9A-Fa-f]{64}$').hasMatch(f)) return f.toUpperCase();
      if ('${d?['error']}'.toLowerCase().contains('account not found')) unopened = true;
    }
    if (unopened) return null;
    throw Unverifiable('No Nano node could be reached.');
  }

  @override
  Future<Map<String, String>> receivables(String account) async {
    for (final url in rpcs) {
      final d = await _ask(url, {
        'action': 'receivable', 'account': account, 'count': '500', 'source': 'true', 'sorting': 'true',
        'threshold': '$centRaw', // under one cent it cannot be a payment, so dust never crowds one out
        'include_only_confirmed': 'false',
      });
      if (d == null || d.containsKey('error') || !d.containsKey('blocks')) continue;
      final blocks = d['blocks'];
      if (blocks is! Map) return {}; // "" is how a node says none
      return {
        for (final e in blocks.entries)
          if (e.value is Map) '${e.key}'.toUpperCase(): '${(e.value as Map)['source']}',
      };
    }
    throw Unverifiable('No Nano node could be reached.');
  }

  @override
  Future<int> confirmations(String hash) async {
    final answers = await Future.wait([
      for (final url in rpcs.toSet())
        _ask(url, {'action': 'block_info', 'json_block': 'true', 'hash': hash}),
    ]);
    return answers.where((d) => '${d?['confirmed']}' == 'true').length;
  }

  @override
  Future<void> prefetch(String head) async {
    if (!_canPrefetch || _ahead.containsKey(head)) return;
    for (final url in rpcs) {
      final chain = await _ask(url, {'action': 'chain', 'block': head, 'count': '100'});
      final hashes = chain?['blocks'];
      if (hashes is! List || hashes.isEmpty) continue;
      final d = await _ask(url, {'action': 'blocks_info', 'json_block': 'true', 'hashes': hashes});
      final blocks = d?['blocks'];
      if (blocks is! Map) continue;
      if (_ahead.length > 2000) _ahead.clear();
      for (final v in blocks.values) {
        final c = v is Map ? v['contents'] : null;
        final b = c is Map<String, dynamic> ? LedgerBlock.parse(c) : null;
        if (b != null) _ahead[b.hash] = b; // filed under the hash WE computed
      }
      return;
    }
    _canPrefetch = false; // no node here offers it; blocks are then read one at a time
  }
}
