// An in-memory Nano network for the currency tests. It enforces what the real one enforces and nothing more.
import 'package:flutter_test/flutter_test.dart';
import 'package:nanodart/nanodart.dart';
import 'package:punte/currency.dart';
import 'package:punte/wallet.dart';

class FakeNano extends LedgerSource {
  final Map<String, LedgerBlock> blocks = {};
  final Map<String, String> heads = {};
  final Map<String, String> open = {}; // unclaimed send -> destination pub
  final Set<String> unsettled = {};
  final Map<String, String> outdated = {}; // answer once with an old head, like a node lagging behind
  int votes = 4, reads = 0;

  Future<Map<String, dynamic>?> process(Map<String, dynamic> j, String subtype) async {
    final b = LedgerBlock.parse(j);
    if (b == null || !b.signedByOwner()) return {'ok': false, 'error': 'bad signature'};
    if ((heads[b.account] ?? zeroHash) != b.previous) return {'ok': false, 'error': 'fork'};
    final before = b.previous == zeroHash ? BigInt.zero : blocks[b.previous]!.balance;
    if (b.balance > before) {
      final src = blocks[b.link];
      if (src == null || open[b.link] != b.pub) return {'ok': false, 'error': 'unreceivable'};
      if (blocks[src.previous]!.balance - src.balance != b.balance - before) {
        return {'ok': false, 'error': 'balance mismatch'};
      }
      open.remove(b.link);
    } else if (b.balance < before) {
      open[b.hash] = b.link;
    }
    blocks[b.hash] = b;
    heads[b.account] = b.hash;
    return {'ok': true, 'hash': b.hash};
  }

  /// Give an account plain XNO, as if bought on an exchange.
  final _bank = NanoWallet('ee' * 32);
  Future<void> fund(NanoWallet w, BigInt raw) async {
    if (!heads.containsKey(_bank.account)) {
      final g = LedgerBlock.parse(_bank.signStateBlock(
          previous: zeroHash, representative: _bank.account,
          balance: BigInt.from(10).pow(37), link: '1' * 64))!;
      blocks[g.hash] = g;
      heads[_bank.account] = g.hash;
    }
    await rawReceive(w, await rawSend(_bank, w.account, raw));
  }

  // What an attacker can do with their own key and no Punte app in the way.
  Future<String> rawSend(NanoWallet w, String to, BigInt raw) async {
    final h = heads[w.account]!;
    final r = await process(
        w.signStateBlock(previous: h, representative: w.account,
            balance: blocks[h]!.balance - raw, link: w.pubOf(to)), 'send');
    expect(r!['ok'], true, reason: '${r['error']}');
    return r['hash'] as String;
  }

  Future<void> rawReceive(NanoWallet w, String hash) async {
    final src = blocks[hash]!;
    final amount = blocks[src.previous]!.balance - src.balance;
    final h = heads[w.account];
    final r = await process(
        w.signStateBlock(previous: h ?? zeroHash, representative: w.account,
            balance: (h == null ? BigInt.zero : blocks[h]!.balance) + amount, link: hash), 'receive');
    expect(r!['ok'], true, reason: '${r['error']}');
  }

  @override
  Future<LedgerBlock?> block(String hash) async { reads++; return blocks[hash]; }
  @override
  Future<String?> frontier(String account) async => outdated.remove(account) ?? heads[account];
  @override
  Future<int> confirmations(String hash) async => unsettled.contains(hash) ? 0 : votes;
  @override
  Future<Map<String, String>> receivables(String account) async {
    final pub = NanoAccounts.extractPublicKey(account).toUpperCase();
    return {for (final e in open.entries) if (e.value == pub) e.key: blocks[e.key]!.account};
  }
}
