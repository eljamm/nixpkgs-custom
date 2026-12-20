{
  lib,
  ...
}:
lib.pipe (lib.readDir ./.) [
  (lib.filterAttrs (name: type: type == "directory" && lib.pathExists (./. + "/${name}/default.nix")))
  (lib.mapAttrs (name: _: import (./. + "/${name}")))
]
