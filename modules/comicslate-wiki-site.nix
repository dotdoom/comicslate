# The comicslate DokuWiki site: core package + php-fpm + nginx + the
# symlink glue, the whole production wiki stack as one module.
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
# from the old installation).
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
  # Per-vhost log directory for access/full/error logs and php-fpm.
  # Smith points it at the data volume: /var/log there is tmpfs, and
  # every log byte written there is a byte of RAM the box lacks.
  logDir ? "/var/log/nginx",
  # Rendered-page micro-cache directory; cache data, not logs, so it
  # lives outside logDir (same volume, its own tree).
  fcgiCacheDir ? "/var/cache/${domain}-fcgi",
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
    # Logs live outside the state tree, beside the web server's own
    # (.htsecure on smith); the state directory is for content.
    logdir = "${logDir}/dokuwiki";
    # 0770/0660 in PHP's decimal notation (504/432): Nix reads a
    # literal `0770` as decimal 770 = 0o1402, which silently produces
    # dr------wT directories. Deliberately WITHOUT the setgid bit:
    # these values are compared against what
    # the umask (0007) yields, and only differing ones make DokuWiki
    # chmod every new file - which the phpfpm unit's
    # RestrictSUIDSGID hardening then rejects with EPERM, flooding
    # the error log on every save. Group inheritance for comicsbot
    # (wwwrun) and the wiki pool (dokuwiki, nginx group) sharing the
    # state tree comes from the setgid bit on the parent directories
    # themselves, which the kernel passes to children automatically.
    dmode = 504;
    fmode = 432;
    # The state local.php carried cachetime=0 from the Greebo era,
    # which silently disables the page cache: every hit became a full
    # re-render, and a swarm of ~500 crawler IPs melted the two cores.
    # Comic pages rarely change and DokuWiki invalidates on edit, so
    # cached content is never stale to readers; one hour caps the
    # blast radius of any missed invalidation.
    cachetime = 3600;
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
        # The site template lives in state. Its style.ini must be
        # registered as the 'default' cascade group, because DokuWiki
        # resolves stylesheet-relative urls against the template web
        # location only for that group (StyleUtils::getWebbase).
        'styleini' => array(
          'default' => array($dokuInc . 'lib/tpl/%TEMPLATE%/style.ini', $state . 'lib/tpl/%TEMPLATE%/style.ini'),
        ),
      );
  '';

  sitePkg = doku.overrideAttrs (prev: {
    postInstall = (prev.postInstall or "") + ''
      install -m 0644 ${preload} $out/share/dokuwiki/inc/preload.php
    '';
  });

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
      "pm.max_children" = 12;
      "pm.start_servers" = 4;
      "pm.min_spare_servers" = 3;
      "pm.max_spare_servers" = 6;
      # PHP workers grow large over time; recycled like the old prefork
      # MaxConnectionsPerChild did.
      "pm.max_requests" = 500;
    }
    // extraPoolConfig;
  };

  # The wiki writes nothing into the store (ProtectSystem=full). Only
  # the log and cache trees are seeded; the state skeleton under
  # ${stateDir} needs no management - DokuWiki creates missing data
  # directories itself (io_savefile/io_mkdir_p), and the modes it
  # gets match dmode/fmode thanks to the phpfpm umask.
  systemd.tmpfiles.rules = [
    # The log directory must exist before nginx or php-fpm open their
    # files; the nginx group carries the wiki pool and wwwrun jobs in.
    "d ${logDir} 2770 root ${webserver.group} -"
    "d ${logDir}/dokuwiki 2770 ${wikiUser} ${webserver.group} -"
    # nginx creates the cache tree as root on startup; the worker
    # (unprivileged) must write into it, so seed it ourselves.
    "d ${fcgiCacheDir} 0770 ${webserver.user} ${webserver.group} - -"
    # nginx's config test runs unprivileged and must be able to open
    # every log it will write; the "f" rule also re-owns files left
    # behind by the old Apache worker user.
    "f ${logDir}/nginx-error.log 0664 ${webserver.user} ${webserver.group} -"
    "f ${logDir}/nginx.access.log 0664 ${webserver.user} ${webserver.group} -"
    "f ${logDir}/${domain}.access.log 0664 ${webserver.user} ${webserver.group} -"
    "f ${logDir}/${domain}.full.log 0664 ${webserver.user} ${webserver.group} -"
    "f ${logDir}/${domain}.error.log 0664 ${webserver.user} ${webserver.group} -"
    # Created by the root php-fpm master with 0600; group-readable
    # so the WebDAV user (the nginx worker) can read it too.
    "f ${logDir}/php-fpm.log 0640 root ${webserver.group} -"
  ];

  # Keeps the bundled-plugin symlinks pointed at the active package
  # (created on first boot, re-pointed on every activation, dangling
  # leftovers from previous generations pruned). The bundled set is
  # read from the package itself, not a mirrored list: a core upgrade
  # that gains or drops a plugin needs no config change. Never touches
  # real directories: those are Extension-Manager-owned state.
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
    enableStrictShellChecks = true;
    script = ''
      pkg=${sitePkg}/share/dokuwiki
      if [ ! -d ${siteRoot} ]; then
        echo "wiki state missing; refusing to link extensions"
        exit 0
      fi
      mkdir -p ${siteRoot}/lib/plugins ${siteRoot}/lib/tpl ${siteRoot}/conf
      find "$pkg/lib/plugins" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' |
      while read -r name; do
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

  # http-context plumbing: the Apache-era detailed log format and the
  # abuse budgets. The maps exempt loopback (nginx does not account
  # empty keys), so comicsbot and health probes are never throttled,
  # while every external client is keyed by its real IP (real_ip has
  # already rewritten it when these evaluate). Rates are set for
  # humans: a reader cannot hold 20 PHP requests per second, a
  # scraper of the idx=/backlink pages (DokuWiki's most expensive
  # renders) can and has been.
  services.nginx.commonHttpConfig = lib.mkBefore ''
    map $remote_addr $external_client {
      default $binary_remote_addr;
      127.0.0.1 "";
      ::1 "";
    }

    map $request_uri $expensive_render {
      default "";
      "~*[\\?&](idx=|do=backlink|do=revisions|do=index|do=search)" $external_client;
    }

    # Constant key for every non-loopback client: with limit_conn
    # this caps machine-wide concurrent PHP renders, so a swarm of
    # slow unique pages sheds fast (429) instead of parking every
    # php-fpm child and taking comicsbot's xmlrpc calls down too.
    map $external_client $external_conns {
      default "render";
      "" "";
    }

    map "$request_method$request_uri" $xmlrpc_call {
      default "";
      "~^POST/lib/exe/xmlrpc\\.php(\\?.*)?$" $external_client;
    }

    # Honest AI crawlers by signature (they declare themselves); a
    # real defense against the spoofed-UA ones lives at the edge
    # (Cloudflare bot score), which a web server cannot replicate.
    map $http_user_agent $ai_crawler {
      default 0;
      "~*(elevenlabs|gptbot|chatgpt-user|oai-searchbot|claudebot|claude-user|claude-web|anthropic-ai|ccbot|perplexitybot|perplexity-user|google-extended|bytespider|diffbot|dataforseo|meta-externalagent|meta-externalhit|amazonbot|applebot-extended|mistralai|duckassistbot|cohere-training-data-crawler|youbot)" 1;
    }

    # Origin micro-cache. DokuWiki renders one page in seconds on
    # this box, and every anonymous page view drags css.php, js.php
    # and a handful of genpng.php icons behind it; Cloudflare never
    # caches any of it because PHP says no-store and none of those
    # URLs look like static files. The swarm eats php-fpm with
    # unique first-visits no per-IP limit can catch; this cache takes
    # every repeat off PHP, cache_lock collapses a stampede on one
    # page into a single render, and use_stale keeps readers on the
    # last good copy while PHP drowns. Freshness: anonymous readers
    # may see a page up to 5 minutes old after an edit; logged-in
    # users (cookie present) always render live.
    fastcgi_cache_path ${fcgiCacheDir} levels=1:2 keys_zone=wiki_pages:64m max_size=200m inactive=30m use_temp_path=off;

    map $http_cookie $wiki_cookie_bypass {
      "" 0;
      default 1;
    }

    map $args $wiki_args_bypass {
      default 0;
      "~(^|&)do=(search|edit|login|logout|register|save|preview|revert|admin|export|plugin)" 1;
    }

    # Background job runners: their HTTP body is a placeholder, but
    # replaying it from cache would suppress the job itself.
    map $request_uri $wiki_uri_bypass {
      default 0;
      "~^/lib/exe/(taskrunner|cron)\\.php$" 1;
    }

    map $request_method $wiki_method_bypass {
      GET 0;
      HEAD 0;
      default 1;
    }

    map "$wiki_cookie_bypass$wiki_args_bypass$wiki_uri_bypass$wiki_method_bypass" $wiki_dynamic {
      default 1;
      "0000" 0;
    }

    # DokuWiki starts a PHP session (Set-Cookie) on every request,
    # including anonymous page views, so cached responses must not
    # replay one shared session cookie to every reader (and readers
    # holding a cookie would bypass the cache forever). Re-adding the
    # upstream header via $upstream_http_set_cookie would join DokuWiki's
    # several login cookies into one comma-joined header that every
    # HTTP client then drops wholesale, silently breaking all logins
    # (browser and XML-RPC clients alike), so each cookie is extracted
    # and re-added as its own header on the dynamic side. The Greebo-era
    # cleanup marker ("deleted") only ever expires a dead legacy cookie
    # and is dropped.
    map $upstream_http_set_cookie $_setcookie_session_raw {
      default "";
      "~(?<m>DokuWiki=[^;,]+)" "$m; path=/; HttpOnly; SameSite=Lax";
    }
    map $upstream_http_set_cookie $_setcookie_login_raw {
      default "";
      "~(?<m>DW[0-9a-f]+=(?!deleted)[^;,]+)" "$m; path=/; HttpOnly; SameSite=Lax";
    }
    # Only on the dynamic side; a cached response must never carry a
    # session cookie, or every reader of the cached entry would get
    # one and then bypass the cache forever.
    map $wiki_dynamic $setcookie_session {
      0 "";
      default "$_setcookie_session_raw";
    }
    map $wiki_dynamic $setcookie_login {
      0 "";
      default "$_setcookie_login_raw";
    }

    # Machine-wide render budget for the expensive pagelist renders.
    # The current swarm shape is ~190 slow distributed IPs (about
    # 3 hits/min each), which no per-IP budget can see; what protects
    # the box and comicsbot is a total. Humans never come close to a
    # shared 5 renders/second; robots collectively do and queue
    # behind each other instead of behind php-fpm.
    map $expensive_render $expensive_total {
      "" "";
      default "render";
    }

    limit_req_zone $external_client zone=wiki_dyn:16m rate=20r/s;
    limit_req_zone $expensive_total zone=wiki_heavy_all:1m rate=5r/s;
    limit_req_zone $expensive_render zone=wiki_heavy:16m rate=60r/m;
    limit_req_zone $xmlrpc_call zone=wiki_xmlrpc:16m rate=10r/m;
    limit_conn_zone $external_client zone=wiki_conn:16m;
    limit_conn_zone $external_conns zone=external_render:1m;

    # The multi-line forensic log the Apache CustomLog used to write.
    log_format comicslate_full "[$time_iso8601]\n  Client: $remote_addr ($http_cf_ipcountry)\n  Request: $http_x_forwarded_proto://$host $request\n  User-Agent: $http_user_agent\n  Referer: $http_referer\n  Server: [$server_addr:$server_port] $server_name\n  Response: HTTP $status $sent_http_location, $body_bytes_sent bytes of $sent_http_content_type ($sent_http_content_encoding) in $request_time sec\n";
  '';

  # Everything logs; nothing lands in /var/log (tmpfs on smith).
  # nginx opens these as root before dropping privileges, so the
  # directory needs no extra rights for the worker.
  services.nginx.logError = "${logDir}/nginx-error.log";

  # Default access log for vhosts without one of their own (the
  # module default would be the compiled-in /var/log/nginx path).
  services.nginx.appendHttpConfig = ''
    access_log ${logDir}/nginx.access.log combined;
  '';

  # The phpfpm module hardcodes syslog; the journal is RAM-backed on
  # smith, so put it on the volume too. php-fpm's master opens it as
  # root before the privilege drop and reopens it on USR2, which is
  # exactly what logrotate's reload does.
  services.phpfpm.settings.error_log = lib.mkForce "${logDir}/php-fpm.log";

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
          # Abusive clients get a fast 429 here instead of queueing
          # behind the php-fpm pool; loopback is exempt via the maps.
          limit_req zone=wiki_dyn burst=60 nodelay;
          limit_req zone=wiki_heavy burst=20 nodelay;
          limit_req zone=wiki_heavy_all burst=15 nodelay;
          limit_req zone=wiki_xmlrpc burst=8 nodelay;
          limit_req_status 429;
          limit_conn external_render 6;
          limit_conn_status 429;

          fastcgi_cache wiki_pages;
          fastcgi_cache_key "$scheme$host$request_uri$http_accept_encoding";
          fastcgi_cache_valid 200 5m;
          fastcgi_cache_valid 404 30s;
          fastcgi_cache_bypass $wiki_dynamic;
          fastcgi_no_cache $wiki_dynamic;
          # DokuWiki always says no-store assuming no front cache;
          # the bypass maps above are the real policy. Set-Cookie
          # must be ignored for the same reason: nginx refuses to
          # store any response carrying one, and DokuWiki sets a
          # session cookie on every request.
          fastcgi_ignore_headers Cache-Control Expires Vary Set-Cookie;
          fastcgi_cache_lock on;
          fastcgi_cache_lock_timeout 25s;
          fastcgi_cache_use_stale error timeout updating;
          fastcgi_hide_header Set-Cookie;
          add_header Set-Cookie $setcookie_session always;
          add_header Set-Cookie $setcookie_login always;
          add_header X-Cache $upstream_cache_status always;
          # add_header here shadows the server-level X-Frame-Options.
          add_header X-Frame-Options "SAMEORIGIN" always;
          # A render still running this long is pathological (huge
          # search or index scan); cut it off instead of letting it
          # hold a php-fpm child hostage while clients time out.
          fastcgi_read_timeout 25s;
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

      if ($ai_crawler) {
        return 403;
      }

      limit_conn wiki_conn 32;
      limit_conn_status 429;

      access_log ${logDir}/${domain}.access.log combined;
      access_log ${logDir}/${domain}.full.log comicslate_full;
      error_log ${logDir}/${domain}.error.log warn;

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
  # The nginx unit sandboxes with ProtectSystem=strict; the log
  # directory on the data volume must be explicitly writable or the
  # error log cannot be opened even by the root master process.
  systemd.services.nginx.serviceConfig.ReadWritePaths = [
    logDir
    fcgiCacheDir
  ];
}
