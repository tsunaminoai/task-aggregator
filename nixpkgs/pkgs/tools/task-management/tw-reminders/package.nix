{ lib, stdenv, fetchFromGitHub, zig_0_16 }:

stdenv.mkDerivation (finalAttrs: {
  pname   = "tw-reminders";
  version = "0.1.0";

  src = fetchFromGitHub {
    owner  = "tsunaminoai";
    repo   = "task-aggregator";
    rev    = "v${finalAttrs.version}";
    hash   = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
  };

  nativeBuildInputs = [ zig_0_16.hook ];

  zigBuildFlags = [ "-Dtool=tw-reminders" ];

  postPatch = ''
    ln -s ${callPackage ./build.zig.zon.nix {}} "$ZIG_GLOBAL_CACHE_DIR/p"
  '';

  passthru.tests.help = lib.runCommand "tw-reminders-help" {} ''
    ${lib.getExe finalAttrs.finalPackage} --help > /dev/null
    touch $out
  '';

  meta = {
    description = "Import reminders tasks into Taskwarrior";
    homepage    = "https://github.com/tsunaminoai/task-aggregator";
    license     = lib.licenses.mit;
    maintainers = [ lib.maintainers.tsunaminoai ];
    platforms   = lib.platforms.darwin;
    mainProgram = "tw-reminders";
  };
})
