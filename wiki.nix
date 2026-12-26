# Packaging of the DokuWiki core as comicslate runs it: upstream Mort
# plus the site's core patches (wiki/patches, scheduled for sunset as
# upstream accepts them).
#
# Everything else the site used to ship in the package (conf overlay,
# language overrides, smiley and interwiki images, web-root statics)
# is runtime state under the site root now; see
# modules/comicslate-wiki-site.nix and adr/ADR-0001. The repo keeps no
# site content of its own.
{ pkgs }:
let
  sitePatches =
    let
      dir = ./wiki/patches;
    in
    map (n: dir + "/${n}") (builtins.attrNames (builtins.readDir dir));

  dokuwikiCore = pkgs.dokuwiki.overrideAttrs (prev: {
    patches = (prev.patches or [ ]) ++ sitePatches;
  });
in
{
  inherit dokuwikiCore;
}
