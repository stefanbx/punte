// THE TEST EXCHANGE SERVER. See lib/exchange_server.dart for the rules and docs/TEST-EXCHANGE.md for setup.
//
//   exchange keygen <file>                 on your own computer: make the till's key
//   exchange init tUSD=0.90 tRON=0.20      once, on the server: value of one unit, in tEUR
//   exchange serve                         answer the app and move the money
//   exchange codes                         payment codes for stocking the till with bin/issuer.dart
//   exchange status | pause | resume | set-rate tUSD=0.91
//
//   PUNTE_EXCHANGE_KEY  the till's seed (a secret). NEVER the issuer key.
//   PUNTE_TEST_ISSUER   the issuer's public address
//   PUNTE_EXCHANGE_DIR  where the journal and settings live (must survive restarts)
//   PUNTE_NODE, PUNTE_RPCS, PORT
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:punte/currency.dart';
import 'package:punte/exchange_server.dart';
import 'package:punte/wallet.dart';

final _env = Platform.environment;
final _dir = _env['PUNTE_EXCHANGE_DIR'] ?? '/data';
final _config = File('$_dir/exchange.json');
final _journal = File('$_dir/journal.jsonl');

Never _stop(String why) {
  stderr.writeln(why);
  exit(1);
}

void _log(String s) => stdout.writeln('${DateTime.now().toUtc().toIso8601String()} $s');

CurrencyWallet _till() {
  final seed = (_env['PUNTE_EXCHANGE_KEY'] ?? '').trim(), issuer = _env['PUNTE_TEST_ISSUER'] ?? '';
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(seed)) _stop('PUNTE_EXCHANGE_KEY is missing or not a key.');
  if (!validAddress(issuer)) _stop('PUNTE_TEST_ISSUER is missing or not an address.');
  final key = NanoWallet(seed.toLowerCase());
  if (key.account == issuer) _stop('That is the ISSUER key. It must never be on a server. Make another with keygen.');
  final node = _env['PUNTE_NODE'] ?? 'https://xchat-alpha-node.fly.dev';
  return CurrencyWallet(key, CurrencyLedger(RpcLedger(rpcs: _env['PUNTE_RPCS']?.split(',')), issuer),
      (block, subtype) async {
    final r = await http
        .post(Uri.parse('$node/api/block_process'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'block': block, 'subtype': subtype}))
        .timeout(const Duration(seconds: 90));
    return jsonDecode(r.body) as Map<String, dynamic>;
  });
}

ExchangeConfig _read() => ExchangeConfig.fromJson(jsonDecode(_config.readAsStringSync()));

void _write(ExchangeConfig c) {
  final tmp = File('${_config.path}.tmp')
    ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(c.toJson()), flush: true);
  tmp.renameSync(_config.path); // the running server sees the old settings or the new, never half
}

Map<int, int> _rates(List<String> args) {
  final out = <int, int>{};
  for (final a in args) {
    final m = RegExp(r'^(\w+)=(\d{1,6})(?:\.(\d{1,6}))?$').firstMatch(a);
    final c = m == null ? null : TestCurrency.bySymbol(m.group(1)!);
    if (c == null || c.code == 978) _stop('Not a rate: $a. Write it like tUSD=0.90 (its value in tEUR).');
    out[c.code] = int.parse(m!.group(2)!) * 1000000 + int.parse((m.group(3) ?? '').padRight(6, '0'));
  }
  return out;
}

void _show(ExchangeConfig c) {
  for (final t in TestCurrency.all.skip(1)) {
    print('1 ${t.symbol} = ${c.rates[t.code]! / 1000000} tEUR');
  }
  print('fee ${c.feeBps / 100}%, at most ${formatCents(c.maxSwap)} tEUR per swap and '
      '${formatCents(c.maxDay)} tEUR per day${c.paused ? '\nPAUSED' : ''}');
}

Future<void> _serve() async {
  final till = _till();
  Exchange? x;
  final web = ExchangeHttp(() => x, behindFly: _env['FLY_APP_NAME'] != null);
  final server = await HttpServer.bind(InternetAddress.anyIPv4, int.parse(_env['PORT'] ?? '8080'));
  server.listen(web.handle);
  _log('listening on ${server.port}');
  var told = false;
  while (true) {
    try {
      if (x == null) {
        // Never start a journal by ourselves: an empty disk is what a lost disk looks like.
        if (_journal.existsSync() && _config.existsSync()) {
          x = Exchange(till, Journal.open(_journal), _read, log: _log);
          _log('open, ${x.journal.swaps.length} past swaps');
        } else if (!told) {
          told = true;
          _log('not set up: run "exchange init"');
        }
      }
      await x?.tick();
    } catch (e) {
      _log('$e');
    }
    await Future<void>.delayed(const Duration(seconds: 3));
  }
}

Future<void> main(List<String> args) async {
  try {
    switch (args) {
      case ['serve']:
        await _serve();
      case ['keygen', final path]:
        final f = File(path);
        if (f.existsSync()) _stop('$path already exists. Refusing to overwrite a key.');
        f.createSync();
        if (!Platform.isWindows && Process.runSync('chmod', ['600', path]).exitCode != 0) _stop('could not protect $path');
        f.writeAsStringSync('PUNTE_EXCHANGE_KEY=${randomSeed()}\n', flush: true);
        print('Key saved to $path. Give it to the server with:  fly secrets import < $path');
      case ['init', ...final rest]:
        final again = rest.contains('--again');
        if (_journal.existsSync()) _stop('Already set up.');
        final c = ExchangeConfig({978: 1000000, ..._rates(rest.where((a) => a != '--again').toList())});
        final till = _till();
        for (final t in TestCurrency.all) {
          if (!again && await till.ledger.src.frontier(till.address(t)) != null) {
            _stop('This till has been used before, so its journal is missing. A swap may have been cut off:\n'
                'restore the journal, or make sure no other server uses this key and run init again with --again.');
          }
        }
        _write(c);
        _journal.createSync(exclusive: true);
        _show(c);
      case ['codes']:
        final till = _till();
        for (final c in TestCurrency.all) {
          print('${c.symbol}  ${till.receiveCode(c)}');
        }
      case ['pause']:
        _write(_read().copy(paused: true));
        print('Paused: no quotes, no payouts. Payments made meanwhile wait until you resume.');
      case ['resume']:
        _write(_read().copy(paused: false));
        print('Open.');
      case ['set-rate', final a, ...final more]:
        final c = _read();
        final n = c.copy(rates: {...c.rates, ..._rates([a, ...more])});
        _write(n);
        _show(n);
      case ['status']:
        _show(_read());
        final till = _till();
        for (final c in TestCurrency.all) {
          print('in the till: ${formatCents(await till.balance(c))} ${c.symbol}');
        }
      default:
        _stop('usage: exchange keygen <file> | init <rates> | serve | codes | status | pause | resume | set-rate <rate>');
    }
  } on FormatException catch (e) {
    _stop(e.message);
  } catch (e) {
    _stop('$e');
  }
  exit(0);
}
