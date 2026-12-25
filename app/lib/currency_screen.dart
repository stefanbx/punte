// The test-currency wallet: balances, receive, send. Reached only when a build names an issuer
// (kTestIssuer in currency.dart). All the rules live there; this file only shows what they say.
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'currency.dart';
import 'exchange.dart';

const _accent = Color(0xFF3E9BFF), _bg = Color(0xFF000000), _card = Color(0xFF0A0A0A);
const _line = Color(0xFF1B1B1D), _text = Color(0xFFE7E9EA), _dim = Color(0xFF71767B);
const _warn = Color(0xFFE0A63A);

class CurrencyScreen extends StatefulWidget {
  final CurrencyWallet wallet;

  /// Opens the camera and returns a payment code, or null.
  final Future<String?> Function(BuildContext)? scan;

  /// Null = no Exchange button.
  final ExchangeClient? exchange;
  const CurrencyScreen({super.key, required this.wallet, this.scan, this.exchange});
  @override
  State<CurrencyScreen> createState() => _CurrencyScreenState();
}

class _CurrencyScreenState extends State<CurrencyScreen> {
  final Map<int, int> _cents = {};
  final Map<int, String> _errors = {};
  final Map<int, Incoming> _in = {};
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (_loading) return;
    setState(() => _loading = true);
    await Future.wait(TestCurrency.all.map((c) async {
      try {
        final got = await widget.wallet.receive(c);
        final cents = await widget.wallet.balance(c);
        _in[c.code] = got;
        _cents[c.code] = cents;
        _errors.remove(c.code);
      } catch (e) {
        // never leave an old number standing as if it had just been checked
        _cents.remove(c.code);
        _errors[c.code] = e is Unverifiable || e is PaymentRefused ? '$e' : 'Could not be checked.';
      }
      if (mounted) setState(() {});
    }));
    if (mounted) setState(() => _loading = false);
  }

  String _note(TestCurrency c) {
    if (_errors[c.code] != null) return 'Balance unavailable: ${_errors[c.code]}';
    final i = _in[c.code];
    if (i == null) return c.name;
    final waiting = i.real.where((p) => !p.settled).fold(0, (a, p) => a + p.cents);
    return [
      c.name,
      if (waiting > 0) '${formatCents(waiting)} arriving',
      if (i.fake > 0) '${i.fake} fake ignored',
      if (i.unchecked > 0) '${i.unchecked} not checked yet',
    ].join(' · ');
  }

  void _sheet(Widget child) => showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        backgroundColor: _bg,
        builder: (ctx) => Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, MediaQuery.of(ctx).viewInsets.bottom + 28),
          child: SingleChildScrollView(child: child),
        ),
      );

  void _receive(TestCurrency c) {
    final code = widget.wallet.receiveCode(c);
    _sheet(Column(children: [
      Text('Receive ${c.symbol}', style: const TextStyle(color: _text, fontSize: 17, fontWeight: FontWeight.w800)),
      const SizedBox(height: 14),
      Container(color: Colors.white, padding: const EdgeInsets.all(10), child: QrImageView(data: code, size: 220)),
      const SizedBox(height: 14),
      SelectableText(code, style: const TextStyle(color: _dim, fontFamily: 'monospace', fontSize: 11.5)),
      const SizedBox(height: 10),
      FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
        onPressed: () => Clipboard.setData(ClipboardData(text: code)),
        icon: const Icon(Icons.copy, size: 17),
        label: const Text('Copy code'),
      ),
    ]));
  }

  void _send(TestCurrency c) => _sheet(_SendForm(
        wallet: widget.wallet,
        currency: c,
        scan: widget.scan,
        done: (cents) {
          Navigator.of(context).pop();
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(backgroundColor: _card, content: Text('Sent ${formatCents(cents)} ${c.symbol}')));
          _refresh();
        },
      ));

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: _bg,
        appBar: AppBar(
          backgroundColor: _bg,
          foregroundColor: _text,
          title: const Text('Test currencies'),
          actions: [
            IconButton(
              tooltip: 'Refresh',
              onPressed: _loading ? null : _refresh,
              icon: _loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh),
            ),
          ],
        ),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                color: _warn.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(10)),
            child: const Text('Test money. It is worth nothing and cannot be exchanged for real currency.',
                style: TextStyle(color: _warn, fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          for (final c in TestCurrency.all) _tile(c),
          if (widget.exchange != null)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
                onPressed: _cents.values.any((v) => v > 0)
                    ? () => _sheet(_ExchangeForm(client: widget.exchange!, held: Map.of(_cents), changed: _refresh))
                    : null,
                icon: const Icon(Icons.currency_exchange, size: 18),
                label: const Text('Exchange'),
              ),
            ),
        ]),
      );

  Widget _tile(TestCurrency c) {
    final cents = _cents[c.code];
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(12), border: Border.all(color: _line)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(cents == null ? '— ${c.symbol}' : '${formatCents(cents)} ${c.symbol}',
            style: const TextStyle(color: _text, fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(height: 2),
        Text(_note(c), style: TextStyle(color: _errors[c.code] == null ? _dim : _warn, fontSize: 12.5)),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(
            child: FilledButton(
              style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
              onPressed: (cents ?? 0) > 0 ? () => _send(c) : null,
              child: const Text('Send'),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(foregroundColor: _text, side: const BorderSide(color: _line)),
              onPressed: () => _receive(c),
              child: const Text('Receive'),
            ),
          ),
        ]),
      ]),
    );
  }
}

InputDecoration _deco(String hint) => InputDecoration(
    hintText: hint, hintStyle: const TextStyle(color: _dim), filled: true, fillColor: _card,
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)));

class _SendForm extends StatefulWidget {
  final CurrencyWallet wallet;
  final TestCurrency currency;
  final Future<String?> Function(BuildContext)? scan;
  final void Function(int cents) done;
  const _SendForm({required this.wallet, required this.currency, required this.done, this.scan});
  @override
  State<_SendForm> createState() => _SendFormState();
}

class _SendFormState extends State<_SendForm> {
  final _to = TextEditingController(), _amount = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _to.dispose();
    _amount.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    final cents = parseCents(_amount.text);
    if (cents == null) {
      setState(() => _error = 'Enter an amount with at most two decimals, like 12.50.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      await widget.wallet.send(_to.text, widget.currency, cents);
      if (mounted) widget.done(cents);
    } catch (e) {
      final known = e is PaymentRefused || e is Unverifiable;
      if (mounted) {
        setState(() {
          _busy = false;
          // a lost answer does not mean a lost payment, so do not invite a second one
          _error = known ? '$e' : 'No answer from the network. Refresh and check your balance before trying again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text('Send ${widget.currency.symbol}',
            style: const TextStyle(color: _text, fontSize: 17, fontWeight: FontWeight.w800)),
        const SizedBox(height: 14),
        TextField(
          key: const Key('to'),
          controller: _to,
          style: const TextStyle(color: _text, fontFamily: 'monospace', fontSize: 13),
          minLines: 1,
          maxLines: 3,
          decoration: _deco('Payment code (punte-test:…)').copyWith(
              suffixIcon: widget.scan == null
                  ? null
                  : IconButton(
                      tooltip: 'Scan',
                      icon: const Icon(Icons.qr_code_scanner, color: _accent),
                      onPressed: () async {
                        final code = await widget.scan!(context);
                        if (code != null && mounted) setState(() => _to.text = code);
                      })),
        ),
        const SizedBox(height: 10),
        TextField(
          key: const Key('amount'),
          controller: _amount,
          style: const TextStyle(color: _text, fontSize: 18),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: _deco('0.00').copyWith(suffixText: widget.currency.symbol),
        ),
        if (_error != null)
          Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_error!, style: const TextStyle(color: Color(0xFFEF6C9B), fontSize: 13))),
        const SizedBox(height: 14),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
          onPressed: _busy ? null : _go,
          child: Text(_busy ? 'Sending…' : 'Send'),
        ),
      ]);
}

class _ExchangeForm extends StatefulWidget {
  final ExchangeClient client;
  final Map<int, int> held;
  final VoidCallback changed;
  const _ExchangeForm({required this.client, required this.held, required this.changed});
  @override
  State<_ExchangeForm> createState() => _ExchangeFormState();
}

class _ExchangeFormState extends State<_ExchangeForm> {
  final _amount = TextEditingController();
  late TestCurrency _from = TestCurrency.all.firstWhere((c) => (widget.held[c.code] ?? 0) > 0);
  late TestCurrency _to = TestCurrency.all.firstWhere((c) => c != _from);
  Quote? _quote;
  Timer? _clock;
  bool _busy = false;
  String? _error, _progress;
  bool _finished = false;

  @override
  void dispose() {
    _clock?.cancel();
    _amount.dispose();
    super.dispose();
  }

  void _clear() {
    _clock?.cancel();
    _quote = null;
    _error = null;
  }

  Future<void> _ask() async {
    final cents = parseCents(_amount.text);
    if (cents == null) {
      setState(() => _error = 'Enter an amount with at most two decimals, like 12.50.');
      return;
    }
    if (cents > (widget.held[_from.code] ?? 0)) {
      setState(() => _error = 'You have ${formatCents(widget.held[_from.code] ?? 0)} ${_from.symbol}.');
      return;
    }
    setState(() { _clear(); _busy = true; });
    try {
      final q = await widget.client.quote(_from, _to, cents);
      if (!mounted) return;
      _quote = q;
      _clock = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {
            if (q.secondsLeft < 5) {
              _clear();
              _error = 'That price expired. Ask for a new one.';
            }
          }));
    } catch (e) {
      _error = e is ExchangeError ? '$e' : 'The exchange could not be reached.';
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _pay() async {
    final q = _quote!;
    _clock?.cancel();
    setState(() { _busy = true; _error = null; _progress = 'Paying ${formatCents(q.pay)} ${q.from.symbol}…'; });
    final String payment;
    try {
      payment = await widget.client.accept(q);
    } catch (e) {
      final known = e is ExchangeError || e is PaymentRefused || e is Unverifiable;
      if (mounted) {
        setState(() {
          _clear();
          _busy = false;
          _progress = null;
          _error = known ? '$e' : 'No answer from the network. Check your balance before trying again.';
        });
      }
      return;
    }
    if (mounted) setState(() => _progress = 'Paid. Waiting for the exchange…');
    for (var i = 0; i < 60 && mounted; i++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      try {
        final s = await widget.client.status(payment);
        if (!s.finished) continue;
        if (!mounted) return;
        setState(() {
          _finished = true;
          _progress = s.state == 'paid'
              ? 'Done. You received ${formatCents(q.get)} ${q.to.symbol}.'
              : 'Refunded. ${s.reason ?? ''}';
        });
        widget.changed();
        return;
      } on ExchangeError {
        continue; // it keeps working on the payment whether or not we can ask about it
      }
    }
    if (mounted) {
      setState(() {
        _finished = true;
        _progress = 'This is taking longer than usual. You can close this: the money or a refund arrives by itself.';
      });
    }
  }

  Widget _pick(String label, TestCurrency value, void Function(TestCurrency) set) => Expanded(
        child: DropdownButtonFormField<TestCurrency>(
          key: Key('$label-${value.code}'),
          initialValue: value,
          dropdownColor: _card,
          style: const TextStyle(color: _text, fontSize: 15),
          decoration: _deco('').copyWith(labelText: label, labelStyle: const TextStyle(color: _dim)),
          items: [for (final c in TestCurrency.all) DropdownMenuItem(value: c, child: Text(c.symbol))],
          onChanged: _busy ? null : (c) => setState(() { _clear(); set(c!); }),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final q = _quote;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
      const Text('Exchange', style: TextStyle(color: _text, fontSize: 17, fontWeight: FontWeight.w800)),
      const SizedBox(height: 14),
      if (_progress != null) ...[
        Text(_progress!, style: const TextStyle(color: _text, fontSize: 15)),
        const SizedBox(height: 14),
        if (_finished)
          FilledButton(
              style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'))
        else
          const LinearProgressIndicator(),
      ] else ...[
        Row(children: [
          _pick('From', _from, (c) {
            if (c == _to) _to = _from;
            _from = c;
          }),
          const SizedBox(width: 10),
          _pick('To', _to, (c) {
            if (c == _from) _from = _to;
            _to = c;
          }),
        ]),
        const SizedBox(height: 10),
        TextField(
          key: const Key('swap-amount'),
          controller: _amount,
          enabled: !_busy,
          style: const TextStyle(color: _text, fontSize: 18),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          onChanged: (_) => setState(_clear), // a price is only for the amount it was asked for
          decoration: _deco('0.00').copyWith(suffixText: _from.symbol),
        ),
        if (q != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(
                'You pay ${formatCents(q.pay)} ${q.from.symbol}\n'
                'You get ${formatCents(q.get)} ${q.to.symbol}, fee included\n'
                'Price held for ${q.secondsLeft}s',
                style: const TextStyle(color: _text, fontSize: 15, height: 1.5)),
          ),
        if (_error != null)
          Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_error!, style: const TextStyle(color: Color(0xFFEF6C9B), fontSize: 13))),
        const SizedBox(height: 14),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: _accent, foregroundColor: Colors.black),
          onPressed: _busy ? null : (q == null ? _ask : _pay),
          child: Text(_busy ? 'One moment…' : (q == null ? 'Get price' : 'Exchange now')),
        ),
      ],
    ]);
  }
}
