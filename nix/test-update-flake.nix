# The flake's check of scripts/update-flake.sh: the SHA256SUMS of a made-up release in, and the
# nix/sources.json it writes compared with the one Nix makes of the same hashes
# (builtins.convertHash). Then the files it has to refuse.
{
  lib,
  runCommandLocal,
  jq,
}:

let
  version = "0.23.0.1-z1";
  repo = "zeliumhq/zelium-linux";
  date = "2026-12-17";

  tarballs = {
    # A leading zero byte and one of 0xff, which a conversion of the hex by hand gets wrong.
    x86_64-linux = {
      file = "zelium-${version}-x86_64_linux.tar.xz";
      hex = "00ff6969a51b22738d598e6353ec86c21f4c69f9bf1308ca3cf18b577ade8fc2";
    };
    aarch64-linux = {
      file = "zelium-${version}-arm64_linux.tar.xz";
      hex = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    };
  };

  # As release.sh's `sha256sum -- *` writes it, with the other packages around the tarballs and
  # the arm64 line in binary mode (" *").
  sha256sums = ''
    1111111111111111111111111111111111111111111111111111111111111111  zelium-${version}-x86_64.AppImage
    ${tarballs.x86_64-linux.hex}  ${tarballs.x86_64-linux.file}
    2222222222222222222222222222222222222222222222222222222222222222  zelium-bin_0.23.0.1+z1-1_amd64.deb
    ${tarballs.aarch64-linux.hex} *${tarballs.aarch64-linux.file}
  '';

  expected = builtins.toJSON {
    inherit version date;
    sources = lib.mapAttrs (_: t: {
      url = "https://github.com/${repo}/releases/download/${version}/${t.file}";
      hash = builtins.convertHash {
        hash = t.hex;
        hashAlgo = "sha256";
        toHashFormat = "sri";
      };
    }) tarballs;
  };
in
runCommandLocal "zelium-update-flake-test"
  {
    nativeBuildInputs = [ jq ];
    inherit sha256sums expected;
    passAsFile = [
      "sha256sums"
      "expected"
    ];
    script = ../scripts/update-flake.sh;
  }
  ''
    run() { bash "$script" --repo ${repo} --date ${date} --output "$PWD/sources.json" "$@"; }

    run "$sha256sumsPath"
    cat sources.json
    jq -S . sources.json > actual
    jq -S . "$expectedPath" > expected
    diff -u expected actual

    run --tag ${version} "$sha256sumsPath"
    jq -S . sources.json | diff -u expected -

    refuse() {
      if run "$@" 2> error; then
        echo "update-flake.sh accepted $*" >&2
        exit 1
      fi
      echo "refused, as it should: $(cat error)"
    }
    refuse --tag 0.23.0.1-z2 "$sha256sumsPath"
    sed 's/-z1-arm64/-z2-arm64/' "$sha256sumsPath" > two-versions
    refuse two-versions
    grep -v _linux.tar.xz "$sha256sumsPath" > no-tarballs
    refuse no-tarballs
    sed 's/-z1-x86_64_linux/-z1.gabc1234-x86_64_linux/' "$sha256sumsPath" > unpinned
    refuse unpinned
    refuse --date 17.12.2026 "$sha256sumsPath"

    touch $out
  ''
