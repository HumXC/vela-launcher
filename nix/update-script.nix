{ writeShellApplication, bash, curl, git, nix, jq, coreutils, gnused, gnugrep, gawk, diffutils }:
writeShellApplication {
  name = "vela-update";
  runtimeInputs = [ bash curl git nix jq coreutils gnused gnugrep gawk diffutils ];
  text = ''
    exec bash ${./update.sh} "$@"
  '';
}
