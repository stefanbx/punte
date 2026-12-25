# Build from the repository root:  fly deploy --config deploy/exchange/fly.toml --ha=false
FROM dart:3.12.2 AS build
WORKDIR /src
COPY deploy/exchange/pubspec.yaml ./
RUN dart pub get
COPY app/lib/currency.dart app/lib/exchange.dart app/lib/exchange_server.dart app/lib/ledger_discovery.dart app/lib/wallet.dart ./lib/
COPY app/lib/crypto/ ./lib/crypto/
COPY app/bin/exchange.dart ./bin/
RUN dart compile exe bin/exchange.dart -o /exchange

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /exchange /usr/local/bin/exchange
CMD ["exchange", "serve"]
