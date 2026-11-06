#!/bin/sh
# Builds the Hex tarball, serves it from a private local registry, and runs
# the live cases in a new Mix project that depends on the package alone.
# Needs SKEG_SERVER_MANIFEST and SKEG_CLI_MANIFEST, like test/live.sh.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/skeg-elixir-consumer-XXXXXX")
trap 'rm -rf "$work"' EXIT
# Registry settings and package cache stay out of the user's ~/.hex.
export HEX_HOME="$work/hex"

cd "$repo"
mix hex.build --output "$work/package.tar" >/dev/null
version=$(tar -xOf "$work/package.tar" metadata.config | sed -n 's/^{<<"version">>,<<"\(.*\)">>}\.$/\1/p')
echo "package skeg $version sha256 $(shasum -a 256 "$work/package.tar" | cut -d' ' -f1)"

mkdir -p "$work/registry/public/tarballs"
cp "$work/package.tar" "$work/registry/public/tarballs/skeg-$version.tar"
openssl genrsa -out "$work/key.pem" 2048 2>/dev/null
openssl rsa -in "$work/key.pem" -pubout -out "$work/key.pub" 2>/dev/null
mix hex.registry build "$work/registry/public" --name local --private-key "$work/key.pem" >/dev/null
# Hex fetches repositories over HTTP only: serve the registry on loopback.
python3 -c '
import http.server, os, sys
os.chdir(sys.argv[1])
handler = http.server.SimpleHTTPRequestHandler
handler.log_message = lambda *args: None
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
print(server.server_address[1], flush=True)
server.serve_forever()
' "$work/registry/public" >"$work/http.port" &
http=$!
trap 'kill $http 2>/dev/null; rm -rf "$work"' EXIT
while [ ! -s "$work/http.port" ]; do sleep 0.1; done
mix hex.repo add local "http://127.0.0.1:$(cat "$work/http.port")" --public-key "$work/key.pub"

cd "$work"
mix new consumer >/dev/null
cd consumer
rm test/consumer_test.exs
mkdir test/support
cp "$repo/test/support/live_server.ex" "$repo/test/support/proxy.ex" test/support/
cp "$repo/test/live_test.exs" "$repo/test/test_helper.exs" test/
cat > mix.exs <<MIX
defmodule Consumer.MixProject do
  use Mix.Project

  def project do
    [
      app: :consumer,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: [{:skeg, "$version", repo: "local"}]
    ]
  end
end
MIX
mix deps.get
mix deps
mix test --only live test/live_test.exs
