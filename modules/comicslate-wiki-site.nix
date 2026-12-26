# The comicslate DokuWiki site: core package + php-fpm + nginx + the
# symlink glue, consumed identically by production (smith) and the test
# VM (dwtest), so what is verified in the VM is literally what ships.
#
# The split of responsibilities (see adr/ADR-0001):
#
#   store  - DokuWiki core (with the sunset-able patches), the generated
#            inc/preload.php and the machine settings protected layer.
#            nginx's root is the store path itself; a core switch is the
#            store path flipping in the generated config, file for file
#            never copied anywhere.
#   state  - siteRoot (conf/, lib/plugins/, lib/tpl/, lib/images/ and
#            the web-root statics): everything a wiki admin owns, via
#            the Extension Manager, the Config Manager or WebDAV.
#            preload.php redirects DOKU_CONF, DOKU_PLUGIN and
#            DOKU_TPLLOCAL into it and re-roots the config cascade, so
#            the stock cascade machinery (no core patches for this)
#            reads and writes every setting there.
#
# There is deliberately no seeding: state is populated by hand (scp
# from the old installation), which is also how dwtest gets its copy.
{
  domain,
  phpPackage,
  # Writable state root: /var/www/comicslate.org on smith,
  # /var/lib/dokuwiki/<site> on the test VM. Holds conf/, lib/ and
  # data/ (stateDir).
  siteRoot,
  stateDir,
  # Mount unit the state lives on (smith: var-www.mount); the extension
  # linker waits for it.
  stateMount ? null,
  # Appended to the store-side protected settings layer (highest
  # cascade priority, invisible to the Config Manager). The test VM
  # neutralizes outbound webhooks here; production needs nothing.
  extraProtected ? { },
  # php-fpm pool extras.
  extraPhpOptions ? { },
  extraPoolConfig ? { },
  serverAliases ? [ ],
  # smith makes the wiki the catch-all for unknown Host headers; the
  # test VM is the only site anyway.
  defaultVhost ? true,
}:
{
  config,
  pkgs,
  lib,
  ...
}:
let
  wikiUser = "dokuwiki";
  webserver = config.services.nginx;

  # Patched core; the store tree is served as-is (no combine, no
  # generated conf: state owns all of it).
  doku = (import ../wiki.nix { inherit pkgs; }).dokuwikiCore;

  # Machine settings: never admin-editable, highest cascade priority.
  # savedir (everything else derives from it) and the file modes the
  # wiki engine and comicsbot's wwwrun jobs need to share the state
  # tree through the nginx group (0770/0660; the Greebo-era values
  # 0750/0640 in the admin-owned local.php would lock wwwrun out of
  # the media farm).
  protectedSettings = {
    savedir = stateDir;
    # 02770/0660 in PHP's decimal notation (504/432). The setgid bit
    # matters: comicsbot (wwwrun, nginx group) and the wiki pool
    # (dokuwiki) share data/media, and every new directory must pass
    # the nginx group to its children for both writers to keep
    # managing each other's files.
    dmode = 1528;
    fmode = 432;
  }
  // extraProtected;

  # render "a.b" = v as $conf['a']['b'] = v;
  confLines =
    set:
    lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        n: v:
        let
          path = map builtins.toJSON (lib.splitString "." n);
          target = "$conf[" + lib.concatStringsSep "][" path + "]";
        in
        "${target} = ${builtins.toJSON v};"
      ) set
    );

  protectedFile = pkgs.writeText "local.protected-${domain}.php" ''
    <?php
    ${confLines protectedSettings}
  '';

  # Bundled-plugin enable/disable defaults kept store-side: an opinion
  # about the core (auth backends never used here, popularity chatter),
  # not admin state. It loads after the core's own plugins.php, and
  # the admin's state plugins.local.php still wins over both.
  pluginsDefaults = pkgs.writeText "plugins.defaults-${domain}.php" ''
    <?php
    $plugins['authad'] = false;
    $plugins['authldap'] = false;
    $plugins['authpdo'] = false;
    $plugins['popularity'] = false;
  '';

  # Included by inc/init.php before any path constant is defined;
  # preload.php itself lives in the package's inc/, so __DIR__ there
  # is the store package root.
  preload = pkgs.writeText "preload.php" ''
    <?php
      $dokuInc = realpath(dirname(__DIR__)) . '/';
      $state = '${siteRoot}/';
      if (!defined('DOKU_PLUGIN')) define('DOKU_PLUGIN', $state . 'lib/plugins/');
      if (!defined('DOKU_TPLLOCAL')) define('DOKU_TPLLOCAL', $state . 'lib/tpl/');
      if (!defined('DOKU_CONF')) define('DOKU_CONF', $state . 'conf/');

      # Re-rooted config cascade: every config file defaults to the
      # state copy with the store copy as fallback (the stock cascade
      # already resolves DOKU_CONF-relative paths into state; listing
      # a group here adds the store fallback and merges Mort's newer
      # defaults under the admin's Greebo-era copies), and the admin's
      # *.local.conf load on top of that. The Config Manager saves
      # main.local to the last local entry and every multi-line
      # setting to its group's last local entry.
      $config_cascade = array(
        'main' => array(
          'default'   => array($dokuInc . 'conf/dokuwiki.php'),
          'local'     => array($state . 'conf/local.php'),
          'protected' => array('${protectedFile}'),
        ),
        'acronyms' => array(
          'default' => array($dokuInc . 'conf/acronyms.conf', $state . 'conf/acronyms.conf'),
          'local'   => array($state . 'conf/acronyms.local.conf'),
        ),
        'entities' => array(
          'default' => array($dokuInc . 'conf/entities.conf', $state . 'conf/entities.conf'),
          'local'   => array($state . 'conf/entities.local.conf'),
        ),
        'interwiki' => array(
          'default' => array($dokuInc . 'conf/interwiki.conf', $state . 'conf/interwiki.conf'),
          'local'   => array($state . 'conf/interwiki.local.conf'),
        ),
        'license' => array(
          'default' => array($dokuInc . 'conf/license.php', $state . 'conf/license.php'),
          'local'   => array($state . 'conf/license.local.php'),
        ),
        'manifest' => array(
          'default' => array($dokuInc . 'conf/manifest.json', $state . 'conf/manifest.json'),
          'local'   => array($state . 'conf/manifest.local.json'),
        ),
        'mediameta' => array(
          'default' => array($dokuInc . 'conf/mediameta.php', $state . 'conf/mediameta.php'),
          'local'   => array($state . 'conf/mediameta.local.php'),
        ),
        'mime' => array(
          'default' => array($dokuInc . 'conf/mime.conf', $state . 'conf/mime.conf'),
          'local'   => array($state . 'conf/mime.local.conf'),
        ),
        'scheme' => array(
          'default' => array($dokuInc . 'conf/scheme.conf', $state . 'conf/scheme.conf'),
          'local'   => array($state . 'conf/scheme.local.conf'),
        ),
        'smileys' => array(
          'default' => array($dokuInc . 'conf/smileys.conf', $state . 'conf/smileys.conf'),
          'local'   => array($state . 'conf/smileys.local.conf'),
        ),
        'wordblock' => array(
          'default' => array($dokuInc . 'conf/wordblock.conf', $state . 'conf/wordblock.conf'),
          'local'   => array($state . 'conf/wordblock.local.conf'),
        ),
        'plugins' => array(
          'default'   => array($dokuInc . 'conf/plugins.php', '${pluginsDefaults}'),
          'local'     => array($state . 'conf/plugins.local.php'),
          'protected' => array($dokuInc . 'conf/plugins.required.php', $state . 'conf/plugins.required.php'),
        ),
        'lang' => array(
          'core'     => array($dokuInc . 'conf/lang/', $state . 'conf/lang/'),
          'plugin'   => array($state . 'conf/plugin_lang/', $dokuInc . 'conf/plugin_lang/'),
          'template' => array($state . 'conf/template_lang/', $dokuInc . 'conf/template_lang/'),
        ),
        # The site template lives in state; its style.ini feeds the
        # CSS/LESS build, with its relative file paths resolved from
        # the web root (where nginx serves state first).
        'styleini' => array(
          'default' => array($dokuInc . 'lib/tpl/%TEMPLATE%/style.ini'),
          'local'   => array($state . 'lib/tpl/%TEMPLATE%/style.ini'),
        ),
      );
  '';

  sitePkg = doku.overrideAttrs (prev: {
    postInstall = (prev.postInstall or "") + ''
      install -m 0644 ${preload} $out/share/dokuwiki/inc/preload.php
    '';
  });

  # The 14 extensions DokuWiki ships in its release tarball (its own
  # isBundled() list minus 'testing', absent from releases). EM treats
  # these as core-managed; here they are symlinks into the active
  # package so a core switch re-points them atomically.
  bundledPlugins = [
    "acl"
    "authad"
    "authldap"
    "authpdo"
    "authplain"
    "config"
    "extension"
    "info"
    "logviewer"
    "popularity"
    "revert"
    "safefnrecode"
    "styling"
    "usermanager"
  ];

  phpOptions = {
    # Doku relies on filesystem lookup a lot, this cache is handy.
    realpath_cache_size = "40M";
    # There's also a limit in CloudFlare, up to 100MB on free plan.
    upload_max_filesize = "15M";
    post_max_size = "15M";
    # Some processes can grow really large.
    memory_limit = "1G";
  }
  // extraPhpOptions;
in
{
  users.users.${wikiUser} = {
    inherit (webserver) group;
    isSystemUser = true;
  };

  services.phpfpm.pools."dokuwiki-${domain}" = {
    user = wikiUser;
    inherit (webserver) group;
    inherit phpPackage phpOptions;
    settings = {
      "listen.owner" = webserver.user;
      "listen.group" = webserver.group;
      "pm" = "dynamic";
      "pm.max_children" = 8;
      "pm.start_servers" = 2;
      "pm.min_spare_servers" = 2;
      "pm.max_spare_servers" = 4;
      # PHP workers grow large over time; recycled like the old prefork
      # MaxConnectionsPerChild did.
      "pm.max_requests" = 500;
    }
    // extraPoolConfig;
  };

  # The wiki writes nothing into the store (ProtectSystem=full), all of
  # this is the data tree.
  systemd.tmpfiles.rules = map (d: "d ${stateDir}/${d} 0770 ${wikiUser} ${webserver.group} - -") [
    "attic"
    "cache"
    "index"
    "locks"
    "log"
    "media"
    "media_attic"
    "media_meta"
    "meta"
    "pages"
    "tmp"
  ];

  # Keeps the bundled-plugin symlinks pointed at the active package
  # (created on first boot, re-pointed on every activation, dangling
  # leftovers from previous generations pruned). Never touches real
  # directories: those are Extension-Manager-owned state.
  systemd.services.wiki-ext-link = {
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ] ++ lib.optional (stateMount != null) stateMount;
    wants = lib.optional (stateMount != null) stateMount;
    before = [
      "phpfpm-dokuwiki-${domain}.service"
      "nginx.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -e
      pkg=${sitePkg}/share/dokuwiki
      if [ ! -d ${siteRoot} ]; then
        echo "wiki state missing; refusing to link extensions"
        exit 0
      fi
      mkdir -p ${siteRoot}/lib/plugins ${siteRoot}/lib/tpl ${siteRoot}/conf
      for name in ${builtins.concatStringsSep " " bundledPlugins}; do
        # Greebo left real directories behind where the symlinks go;
        # a frozen core copy would drift, so replace them.
        target=${siteRoot}/lib/plugins/$name
        if [ -d "$target" ] && [ ! -L "$target" ]; then
          rm -rf "$target"
        fi
        ln -sfn "$pkg/lib/plugins/$name" "$target"
      done
      # Dangling symlinks are leftovers of previous generations.
      find ${siteRoot}/lib/plugins -maxdepth 1 -xtype l -delete
      # -h: bundled symlinks must not be dereferenced into the store.
      chown -hR ${wikiUser}:${webserver.group} ${siteRoot}/lib ${siteRoot}/conf
      find ${siteRoot}/lib ${siteRoot}/conf -type d -exec chmod 0770 {} +
    '';
  };

  services.nginx = {
    enable = true;
    # Production traffic arrives only through cloudflared on loopback,
    # matching the old Apache Listen directives; the test VM overrides
    # this because slirp port forwarding reaches it on its real
    # interface.
    defaultListenAddresses = lib.mkDefault [
      "127.0.0.1"
      "[::1]"
    ];
    # Matched the old Apache/PHP upload budget.
    clientMaxBodySize = "15M";
    recommendedGzipSettings = true;
    recommendedOptimisation = true;
  };

  services.nginx.virtualHosts.${domain} = {
    inherit serverAliases;
    default = defaultVhost;

    # The webroot is the store package; everything admin-editable is
    # either state by redirect (PHP through preload) or served from
    # state first by the locations below.
    root = "${sitePkg}/share/dokuwiki";

    locations = {
      "/" = {
        index = "doku.php";
        extraConfig = "try_files $uri $uri/ @statefile;";
      };

      # Any real file living in state (chatter JSON, the verification
      # documents, uploads under /_/) is served statically, as Apache
      # served it from the single docroot. PHP never reaches here: the
      # regex location below catches it first and runs store code.
      "@statefile" = {
        extraConfig = ''
          internal;
          root ${siteRoot};
          try_files $uri @dokuwiki;
        '';
      };

      # The module's named location does not strip the optional language
      # namespace prefix that the old .htaccess did ((s?..[/:])? before
      # the media path); reproduce the production rules verbatim.
      "@dokuwiki" = {
        extraConfig = ''
          rewrite ^/_media/(s?..[/:])?(.*) /lib/exe/fetch.php?media=$2 last;
          rewrite ^/_detail/(s?..[/:])?(.*) /lib/exe/detail.php?media=$2 last;
          rewrite ^/_export/([^/]+)[/:](.*) /doku.php?do=export_$1&id=$2 last;
          rewrite ^/(.*) /doku.php?id=$1&$args last;
        '';
      };

      "~ /(conf/|bin/|inc/|vendor/|install\\.php)" = {
        extraConfig = "deny all;";
      };

      # Apache's FilesMatch deny from the old .htaccess: dot/underscore
      # "ht" files, "!", README and VERSION are never web-served.
      "~ (^|/)([._]ht|!|README$|VERSION$)" = {
        extraConfig = "deny all;";
      };

      # X-Sendfile/X-Accel endpoint for fetch.php (media lives in state).
      "~ ^/data/" = {
        root = "${stateDir}";
        extraConfig = "internal;";
      };

      # Admin block for /admin.php (the Greebo-era stub page): served
      # as static HTML from state, never executed, so the /admin URL
      # keeps showing the joke instead of DokuWiki's login.
      "= /admin.php" = {
        extraConfig = ''
          root ${siteRoot};
          default_type text/html;
          try_files /admin.php =404;
        '';
      };

      # Admin-editable /lib content: state first (plugin/template
      # statics, the template, smiley and interwiki images, the
      # verification files rewritten here by the legacy rules), store
      # package under the same URLs as fallback. Mirrors the
      # state-first PHP resolution in preload and patch 14. Case-
      # insensitive like Apache's case-sensitive-but-filename-literally
      # serving: the legacy WMT*.HTML verification files are uppercase.
      "~* ^/lib/.+\\.(js|css|gif|png|ico|jpg|jpeg|svg|woff2?|ttf|eot|map|html?)$" = {
        priority = 10;
        extraConfig = ''
          root ${siteRoot};
          try_files $uri @storedoku;
          expires 365d;
        '';
      };

      # Web-root statics the store package does not ship (verification
      # files aside, those ride in lib/): favicon, robots.txt, banner,
      # the admin joke's image, and the mis-named Greebo relics
      # (*.php1/*.htm1/*.html1), which existed as plain statics before.
      "~* ^/[^/]+\\.(ico|gif|jpg|jpeg|png|txt|html?|php1|htm1|html1)$" = {
        priority = 10;
        extraConfig = ''
          root ${siteRoot};
          try_files $uri @storedoku;
          expires 365d;
        '';
      };

      "@storedoku" = {
        extraConfig = ''
          internal;
          root ${sitePkg}/share/dokuwiki;
          expires 365d;
        '';
      };

      # PHP always executes from the store package: state-side PHP is
      # either reached through core (plugins, templates) or not at all.
      "~ \\.php$" = {
        extraConfig = ''
          try_files $uri $uri/ /doku.php;
          include ${webserver.package}/conf/fastcgi_params;
          fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
          fastcgi_param REDIRECT_STATUS 200;
          # The template farm emits a header block that overflows the
          # 8k default when gzip is negotiated, which nginx surfaces as
          # "upstream sent too big header" (502). Apache had no cap.
          fastcgi_buffer_size 32k;
          fastcgi_buffers 8 32k;
          fastcgi_busy_buffers_size 64k;
          fastcgi_pass unix:${config.services.phpfpm.pools."dokuwiki-${domain}".socket};
        '';
      };
    };

    extraConfig = ''
      # The tunnel dials loopback and forwards CF-Connecting-IP; make
      # $remote_addr the visitor again so the ipban plugin, ACL-by-IP
      # and the access log keep working (the mod_remoteip replacement).
      set_real_ip_from 127.0.0.1;
      set_real_ip_from ::1;
      real_ip_header CF-Connecting-IP;
      real_ip_recursive on;

      access_log /var/log/nginx/${domain}.access.log combined;

      add_header X-Frame-Options "SAMEORIGIN" always;

      if ($host ~* "^www\.(.*)$") {
        return 301 "https://$1$request_uri";
      }

      # Legacy URLs from the Greebo .htaccess; the verification files
      # they land on are state files under lib/.
      rewrite "^/(go.*|my.*|pi.*|wm.*|ya.*)\.html$" /lib/$1.html last;
      rewrite "^/(WMT.*).HTML$" /lib/$1.HTML last;
      rewrite "^/ADS.txt$" /lib/ADS.txt last;
      rewrite "^/index.php$" /doku.php last;
      rewrite "^/index$" /doku.php last;
    '';
  };

  systemd.services."phpfpm-dokuwiki-${domain}".serviceConfig.LimitNOFILE = 65536;
  systemd.services.nginx.serviceConfig.LimitNOFILE = 65536;
}
