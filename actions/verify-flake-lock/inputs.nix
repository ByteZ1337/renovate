file:
let
  flake = import file;

  normalize = input: {
    follows = input.follows or null;
    flake = input.flake or true;
    ref =
      if input ? url then
        builtins.parseFlakeRef input.url
      else if input ? type then
        removeAttrs input [ "inputs" "follows" "flake" ]
      else
        null;
    inputs = builtins.mapAttrs (_: normalize) (input.inputs or { });
  };

  # outputs args that aren't in inputs come from the registry
  implicit = builtins.mapAttrs (_: _: { }) (builtins.functionArgs flake.outputs);
in
builtins.mapAttrs (_: normalize) (removeAttrs (implicit // (flake.inputs or { })) [ "self" ])
