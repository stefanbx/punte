// THE TEST ISSUER'S DESK. Run it on the issuer's own computer; the key never goes near the app or a node.
//
//   dart run bin/issuer.dart keygen                      make the key (once), print the address to build with
//   dart run bin/issuer.dart fund                        pick up XNO sent to the issuer to carry payments
//   dart run bin/issuer.dart issue <payment-code> <amount>
//   dart run bin/issuer.dart redemptions [accept]        money sent back; "accept" destroys it for good
//   dart run bin/issuer.dart supply                      created / destroyed / outstanding, from the ledger
//
//   PUNTE_ISSUER_KEY  key file   (default ~/.punte/test-issuer.key)
//   PUNTE_NODE        Punte node that adds proof-of-work and broadcasts
//
// Use the issuer account for NOTHING else: any amount it sends that ends in 978, 840 or 946 is new money.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:http/http.dart' as http;
import 'package:punte/currency.dart';
import 'package:punte/wallet.dart';

Never _stop(String why) {
  stderr.writeln(why);
  exit(1);
}

File get _keyFile => File(Platform.environment['PUNTE_ISSUER_KEY'] ??
    '${Platform.environment['HOME'] ?? Platform.environment['USERPROFILE']}/.punte/test-issuer.key');

void _keygen() {
  final f = _keyFile;
  if (f.existsSync()) _stop('${f.path} already exists. Refusing to overwrite an issuer key.');
  f.parent.createSync(recursive: true);
  f.createSync();
  if (!Platform.isWindows && Process.runSync('chmod', ['600', f.path]).exitCode != 0) {
    _stop('could not protect ${f.path}');
  }
  final rnd = Random.secure();
  final seed = List.generate(32, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  f.writeAsStringSync(seed, flush: true);
  final account = NanoWallet(seed).account;
  print('Key saved to ${f.path}. Back it up offline and show it to nobody: it can create money.\n\n'
      'Issuer address:\n  $account\n\n'
      '1. Send it a little XNO to carry payments (100 units need 0.01 XNO), then run: fund\n'
      '2. Build the app with:  --dart-define=PUNTE_TEST_ISSUER=$account');
}

Issuer _open() {
  final f = _keyFile;
  if (!f.existsSync()) _stop('No issuer key at ${f.path}. Run keygen first.');
  if (!Platform.isWindows && f.statSync().mode & 0x3f != 0) {
    _stop('${f.path} can be read by other users. Run: chmod 600 ${f.path}');
  }
  final key = NanoWallet(f.readAsStringSync().trim());
  final node = Platform.environment['PUNTE_NODE'] ?? 'https://xchat-alpha-node.fly.dev';
  final rpcs = Platform.environment['PUNTE_RPCS']?.split(',');
  return Issuer(key, CurrencyLedger(RpcLedger(rpcs: rpcs), key.account), (block, subtype) async {
    final r = await http
        .post(Uri.parse('$node/api/block_process'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'block': block, 'subtype': subtype}))
        .timeout(const Duration(seconds: 90));
    return jsonDecode(r.body) as Map<String, dynamic>;
  });
}

bool _confirm(String q) {
  stdout.write('$q [y/N] ');
  return stdin.readLineSync()?.trim().toLowerCase() == 'y';
}

Future<void> main(List<String> args) async {
  try {
    switch (args) {
      case ['keygen']:
        _keygen();
      case ['fund']:
        final raw = await _open().claimFunding();
        print(raw == BigInt.zero ? 'Nothing settled to pick up yet.' : 'Picked up ${raw / BigInt.from(10).pow(30)} XNO.');
      case ['issue', final code, final amount]:
        final to = parsePayCode(code);
        final cents = parseCents(amount);
        if (to == null) _stop('That is not a valid test payment code.');
        if (cents == null) _stop('That is not a valid amount.');
        if (!_confirm('Create ${formatCents(cents)} ${to.currency.symbol} for ${to.address}?')) return;
        print('Issued. Block ${await _open().mint(code, cents)}');
      case ['redemptions'] || ['redemptions', 'accept']:
        final issuer = _open();
        for (final c in TestCurrency.all) {
          final r = await issuer.redemptions(c);
          for (final p in r.real) {
            print('${formatCents(p.cents)} ${c.symbol} from ${p.from}  ${p.settled ? '' : '(not settled yet)'}');
            if (args.length == 2 && p.settled) {
              await issuer.accept(p);
              print('  accepted and destroyed');
            }
          }
          if (r.fake > 0) print('${r.fake} fake ${c.symbol} payment(s) ignored');
          if (r.unchecked > 0) print('${r.unchecked} ${c.symbol} payment(s) could not be checked; try again');
        }
      case ['supply']:
        final issuer = _open();
        for (final c in TestCurrency.all) {
          final s = await issuer.supply(c);
          print('${c.symbol}: created ${formatCents(s.minted)}, destroyed ${formatCents(s.redeemed)}, '
              'outstanding ${formatCents(s.minted - s.redeemed)}');
        }
      default:
        _stop('usage: issuer.dart keygen | fund | issue <payment-code> <amount> | redemptions [accept] | supply');
    }
  } catch (e) {
    _stop('$e');
  }
  exit(0);
}
