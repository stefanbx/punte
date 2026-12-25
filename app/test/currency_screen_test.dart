// The test-currency screen must never show a number it could not check, and must say the money is not real.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:punte/currency.dart';
import 'package:punte/currency_screen.dart';
import 'package:punte/exchange.dart';
import 'package:punte/wallet.dart';

class _StubWallet implements CurrencyWallet {
  bool offline = false;
  int held = 5000;
  final sent = <int>[];
  @override
  final NanoWallet main = NanoWallet('aa' * 32);
  @override
  String address(TestCurrency c) => main.currencyWallet(c.code).account;
  @override
  String receiveCode(TestCurrency c) => payCode(c, address(c));
  @override
  Future<int> balance(TestCurrency c) async => c.code == 978 ? held : 0;
  @override
  Future<Incoming> receive(TestCurrency c) async {
    if (offline) throw Unverifiable('No Nano node could be reached.');
    return Incoming()..fake = c.code == 978 ? 2 : 0;
  }
  @override
  Future<String> send(String code, TestCurrency c, int cents) async {
    if (parsePayCode(code) == null) throw PaymentRefused('That is not a valid test payment code.');
    sent.add(cents);
    held -= cents;
    return 'x';
  }
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _StubExchange implements ExchangeClient {
  final accepted = <Quote>[];
  String state = 'paid';
  @override
  Future<Quote> quote(TestCurrency from, TestCurrency to, int cents) async =>
      Quote(from, to, cents, cents * 5, 'x', const Duration(seconds: 30));
  @override
  Future<String> accept(Quote q) async { accepted.add(q); return 'h'; }
  @override
  Future<SwapStatus> status(String payment) async => SwapStatus(state, 'No stock.');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  testWidgets('no Exchange button unless the build names an exchange', (t) async {
    await t.pumpWidget(MaterialApp(home: CurrencyScreen(wallet: _StubWallet())));
    await t.pumpAndSettle();
    expect(find.text('Exchange'), findsNothing);
  });

  for (final state in ['paid', 'refunded']) {
    testWidgets('exchange: price first, then pay; changing the amount drops the price ($state)', (t) async {
      final x = _StubExchange()..state = state;
      t.view.physicalSize = const Size(1200, 3000);
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(home: CurrencyScreen(wallet: _StubWallet(), exchange: x)));
      await t.pumpAndSettle();
      await t.tap(find.text('Exchange'));
      await t.pumpAndSettle();
      await t.enterText(find.byKey(const Key('swap-amount')), '99');
      await t.tap(find.text('Get price'));
      await t.pumpAndSettle();
      expect(find.text('You have 50.00 tEUR.'), findsOneWidget);
      await t.enterText(find.byKey(const Key('swap-amount')), '10');
      await t.tap(find.text('Get price'));
      await t.pump();
      await t.pump();
      expect(find.textContaining('You get 50.00 tUSD'), findsOneWidget);
      await t.enterText(find.byKey(const Key('swap-amount')), '11');
      await t.pump();
      expect(find.textContaining('You get'), findsNothing);
      await t.tap(find.text('Get price'));
      await t.pump();
      await t.pump();
      await t.tap(find.text('Exchange now'));
      await t.pump();
      expect(x.accepted.single.pay, 1100);
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      expect(find.textContaining(state == 'paid' ? 'You received 55.00 tUSD' : 'Refunded. No stock.'), findsOneWidget);
    });
  }

  testWidgets('shows checked balances, flags fakes, and drops a balance it cannot re-check', (t) async {
    final w = _StubWallet();
    await t.pumpWidget(MaterialApp(home: CurrencyScreen(wallet: w)));
    await t.pumpAndSettle();
    expect(find.text('50.00 tEUR'), findsOneWidget);
    expect(find.textContaining('2 fake ignored'), findsOneWidget);
    expect(find.textContaining('worth nothing'), findsOneWidget);
    w.offline = true;
    await t.tap(find.byTooltip('Refresh'));
    await t.pumpAndSettle();
    expect(find.text('50.00 tEUR'), findsNothing);
    expect(find.textContaining('Balance unavailable'), findsWidgets);
  });

  testWidgets('sending: bad input is refused, good input sends exactly what was typed', (t) async {
    final w = _StubWallet();
    await t.pumpWidget(MaterialApp(home: CurrencyScreen(wallet: w)));
    await t.pumpAndSettle();
    await t.tap(find.text('Send').first);
    await t.pumpAndSettle();
    final go = find.widgetWithText(FilledButton, 'Send').last;
    await t.enterText(find.byKey(const Key('amount')), '1.239');
    await t.tap(go);
    await t.pumpAndSettle();
    expect(find.textContaining('at most two decimals'), findsOneWidget);
    await t.enterText(find.byKey(const Key('amount')), '12,50');
    await t.tap(go);
    await t.pumpAndSettle();
    expect(find.textContaining('not a valid test payment code'), findsOneWidget);
    expect(w.sent, isEmpty);
    await t.enterText(find.byKey(const Key('to')), payCode(TestCurrency.eur, NanoWallet('bb' * 32).account));
    await t.tap(go);
    await t.pumpAndSettle();
    expect(w.sent, [1250]);
    expect(find.text('37.50 tEUR'), findsOneWidget);
  });

  testWidgets('the receive sheet shows this wallet’s code', (t) async {
    final w = _StubWallet();
    await t.pumpWidget(MaterialApp(home: CurrencyScreen(wallet: w)));
    await t.pumpAndSettle();
    await t.tap(find.text('Receive').first);
    await t.pumpAndSettle();
    expect(find.text(w.receiveCode(TestCurrency.eur)), findsOneWidget);
  });
}
