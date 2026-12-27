# Packaging of the DokuWiki core as comicslate runs it: upstream Mort
# plus the site's core patches.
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
    # TODO: all of wiki/patches are site hacks carried from Greebo.
    # Only 09-pagediff-urldecode looks like an upstreamable bug fix;
    # the rest are product decisions likely to stay local forever.
    # Decide: propose 09 upstream and retire it when merged, or
    # accept the set as permanent and stop revisiting.
    patches = (prev.patches or [ ]) ++ sitePatches;
  });
in
{
  inherit dokuwikiCore;
}
