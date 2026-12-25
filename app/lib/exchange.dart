// Swapping one test currency for another: the app's half, and the wire format both halves share.
//
// The app asks for a quote, shows it, and pays the exchange an ordinary payment. Nothing the app says
// can change the price: the server computes it, and pays only against money it has verified itself.
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'currency.dart';
import 'wallet.dart';

/// Set at build time; empty = no Exchange button.  --dart-define=PUNTE_TEST_EXCHANGE=https://...
const String kTestExchange = String.fromEnvironment('PUNTE_TEST_EXCHANGE');

class ExchangeError implements Exception {
  final String why;
  ExchangeError(this.why);
  @override
  String toString() => why;
}

/// Signed by the account that will pay, so nobody can redirect somebody else's payout.
String quoteMsg(NanoWallet any, int from, int to, int cents, String payer, String payout, int ts) =>
    any.sigCanon('exchange-quote', [from, to, cents, payer, payout, ts]);

class Quote {
  final TestCurrency from, to;
  final int pay, get;
  final String deposit; // payment code of the exchange's till
  final Duration validFor;
  final Stopwatch _age = Stopwatch()..start();
  Quote(this.from, this.to, this.pay, this.get, this.deposit, this.validFor);
  int get secondsLeft => (validFor - _age.elapsed).inSeconds.clamp(0, 9999);
}

/// state: waiting | paying | paid | refunded
class SwapStatus {
  final String state;
  final String? reason;
  SwapStatus(this.state, this.reason);
  bool get finished => state == 'paid' || state == 'refunded';
}

class ExchangeClient {
  final String base;
  final CurrencyWallet wallet;
  final http.Client _http;
  ExchangeClient(this.base, this.wallet, {http.Client? client}) : _http = client ?? http.Client();

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) async {
    final Map<String, dynamic> d;
    try {
      final r = await _http
          .post(Uri.parse('$base$path'),
              headers: const {'content-type': 'application/json'}, body: jsonEncode(body))
          .timeout(const Duration(seconds: 15));
      d = jsonDecode(r.body) as Map<String, dynamic>;
    } catch (_) {
      throw ExchangeError('The exchange did not answer.');
    }
    if (d['ok'] != true) throw ExchangeError('${d['error'] ?? 'The exchange refused.'}');
    return d;
  }

  Future<Quote> quote(TestCurrency from, TestCurrency to, int cents) async {
    final payer = wallet.address(from), payout = wallet.address(to);
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final key = wallet.main.currencyWallet(from.code);
    final d = await _post('/quote', {
      'from': from.code, 'to': to.code, 'cents': cents, 'payer': payer, 'payout': payout, 'ts': ts,
      'sig': key.signMsg(quoteMsg(key, from.code, to.code, cents, payer, payout, ts))['sig'],
    });
    final get = d['get'], secs = d['valid_for'], deposit = d['deposit'];
    if (get is! int || get <= 0 || secs is! int || deposit is! String ||
        parsePayCode(deposit)?.currency.code != from.code) {
      throw ExchangeError('The exchange sent an answer that makes no sense.');
    }
    return Quote(from, to, cents, get, deposit, Duration(seconds: secs));
  }

  /// Pay for a quote. Returns the payment's hash, to follow with [status].
  Future<String> accept(Quote q) async {
    if (q.secondsLeft < 5) throw ExchangeError('That price has expired. Ask for a new one.');
    final hash = await wallet.send(q.deposit, q.from, q.pay);
    try {
      await _post('/paid', {'from': q.from.code, 'payment': hash});
    } catch (_) {
      // only a hint to look now; the exchange also finds the payment on its own
    }
    return hash;
  }

  Future<SwapStatus> status(String payment) async {
    final d = await _post('/status', {'payment': payment});
    return SwapStatus('${d['state']}', d['reason'] as String?);
  }
}
