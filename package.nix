{
  lib,
  stdenv,
  cmake,
  pkg-config,
  makeWrapper,
  libpng,
  zlib,
  stratagus,
  innoextract,
  ffmpeg,
  timidity,
  zenity,
  which,
}:
let
  runtimeTools = [ innoextract ffmpeg timidity zenity which ];
in
stdenv.mkDerivation {
  pname = "war1gus-launcher";
  version = "unstable";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./CMakeLists.txt ./cmake ./cmake_uninstall.cmake.in
      ./war1gus.cpp ./war1tool.cpp ./xmi2mid.cpp ./xmi2mid.h ./scale2x.cpp ./scale2x.h
      ./endian.h ./dirent_msvc.h ./war1gus.desktop.in ./war1gus.png ./war1gus.xpm
      ./campaigns ./maps ./shaders ./contrib
      (lib.fileset.difference
        (lib.fileset.fileFilter (f: f.hasExt "lua" && f.name != "wc1-config.lua") ./scripts)
        (lib.fileset.maybeMissing ./scripts/ai/war1gus))
    ];
  };
  nativeBuildInputs = [ cmake pkg-config makeWrapper ];
  buildInputs = [ libpng zlib ];
  cmakeFlags = [
    "-DENABLE_VENDORED_LIBS=OFF"
    "-DGAMEDIR:STRING=bin"
    "-DSTRATAGUS=${stratagus}/bin/stratagus"
    "-DSTRATAGUS_INCLUDE_DIR=${stratagus}/include"
  ];

  postInstall = ''
    assets="$out/share/games/stratagus/war1gus"
    wrapProgram "$out/bin/war1tool" --prefix PATH : ${lib.makeBinPath [ ffmpeg timidity ]}
    wrapProgram "$out/bin/war1gus" \
      --prefix PATH : ${lib.makeBinPath runtimeTools} \
      --run 'data="''${WAR1GUS_DATA_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/stratagus/data.War1gus}"' \
      --run 'if [[ $1 != --help && $1 != -h && -f "$data/war1data" ]]; then
        ${lib.getExe cmake} -DWAR1GUS_SOURCE_DIR='"$assets"' -DWAR1GUS_DATA_DIR="$data" -P ${./cmake/sync-runtime.cmake}
      fi'
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/war1tool" -V
    "$out/bin/war1tool" -h | grep -F 'Usage:'
    "$out/bin/war1gus" --help | grep -F -- --train
    runHook postInstallCheck
  '';
  passthru = { inherit runtimeTools; };
  meta.mainProgram = "war1gus";
}
