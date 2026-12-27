{
  lib,
  persistenceCommon,
  modulesPath,
  pkgs,
  config,
  identities,
  phps,
  ...
}:
let
  # The site definition is shared verbatim with the test VM; all wiki
  # settings are state on the volume now (Config Manager owns them).
  comicslate-wiki-site = import ../../modules/comicslate-wiki-site.nix {
    domain = "comicslate.org";
    phpPackage = phps.php83.withExtensions ({ all, enabled }: enabled ++ [ all.opcache ]);
    stateDir = "/var/www/comicslate.org/data";
    siteRoot = "/var/www/comicslate.org";
    stateMount = "var-www.mount";
    # /var/log is tmpfs on smith; every log lives on the data volume,
    # where Apache kept them. The fastcgi render cache is data, not
    # logs, so it gets a sibling tree rather than hiding in log/.
    logDir = "/var/www/.htsecure/log";
    fcgiCacheDir = "/var/www/.htsecure/cache/fcgi";
    # comicsbot renders through http://127.0.0.1/ sending Host: render
    # (a fake hostname dodges Chrome's hardcoded HSTS entry for
    # comicslate.org); the old Apache had the same alias.
    serverAliases = [ "render" ];
    extraPhpOptions = {
      # sendmail command line working with nullmailer
      sendmail_path = "${config.security.wrapperDir}/sendmail -t -i";
      # The old Apache-embedded PHP ran with opcache enabled; the
      # extension itself comes from phpPackage above.
      "opcache.enable" = "1";
      "opcache.memory_consumption" = "128";
      "opcache.interned_strings_buffer" = "8";
      "opcache.max_accelerated_files" = "20000";
    };
  };
in
{
  imports = [
    comicslate-wiki-site
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  boot.loader.grub.configurationLimit = 5;

  networking.hostName = "smith";
  networking.domain = "comicslate.org";

  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts = [ 9273 ]; # telegraf (Prometheus client)
  networking.nftables.enable = true;

  services.qemuGuest.enable = true;
  # workaround because the console defaults to serial
  boot.kernelParams = [ "console=tty" ];
  # initialize the display early to get a complete log
  boot.initrd.kernelModules = [ "virtio_gpu" ];

  sops.secrets.root-password = {
    sopsFile = secrets/root-password.bin;
    format = "binary";
    neededForUsers = true;
  };
  users.users.root.hashedPasswordFile = config.sops.secrets.root-password.path;
  # Impermanence kicks off AFTER users are created; we need to access the host
  # key before that, to provision neededForUsers=true secrets such as the root
  # password.
  # https://github.com/nix-community/impermanence/issues/282
  sops.age.sshKeyPaths = [ "${persistenceCommon}/etc/ssh/ssh_host_ed25519_key" ];

  users.users.root.openssh.authorizedKeys.keys = (identities.getAccessKeys { user = "artem"; }) ++ [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPYCsprpT+Q8L4X4hXUjF3/0P1ACYvPuP+WQSjyllxeQ root@nas"
  ];
  networking.hostId = "474ffba4";

  systemd.network.enable = true;
  networking.useDHCP = false;
  networking.dhcpcd.enable = false;

  systemd.network.networks."20-ether-static" = {
    matchConfig.Name = "en*"; # only physical interfaces - avoid managing veth.
    networkConfig = {
      # - fetch GitHub (nixpkgs)
      # - fetch ghcr.io (RSS bot)
      # - fetch RSS feeds (RSS bot)
      # - connect to Discord (RSS bot)
      DHCP = "ipv4";
      Address = [ "2a01:4f9:c010:dff6::2/64" ];
    };
    routes = [
      { Gateway = "fe80::1"; }
    ];
  };

  # VM limitations:
  # 1. IPv4 required for GitHub access (wtf lol?). You can remove
  #    this paid address once nixos-rebuild works remotely.
  # 2. disko-install is copying files into /nix (overlayfs on iso)
  #    first, running out of 2GB RAM, so we use nixos-install directly.
  #
  # Installation:
  # 1. Mount NixOS ISO
  # 2. sudo passwd
  # 3. ip addr add pref::2/64 dev enp1s0 &&
  #    ip ro add default via fe80::1 dev enp1s0
  # 4. ssh-copy-id
  # 5. sudo passwd -l root
  # 6. rm -rf comicslate/{result,*.qcow2,.direnv}
  #    scp -r comicslate root@smith.comicslate.org
  # 7. nix --extra-experimental-features 'nix-command flakes' \
  #      run nixpkgs#disko -- \
  #        --yes-wipe-all-disks \
  #        --flake ~/comicslate#smith \
  #        --mode destroy,format,mount
  # 8. cd /mnt && nixos-install --flake ~/comicslate#smith
  # 9. reboot
  disko.devices = {
    disk = {
      root = {
        device = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_106759408";
        type = "disk";
        content = {
          # x86 Hetzner VMs only support legacy (non-EFI) boot.
          # Assuming 20GB+ disk.
          # ZFS doesn't make sense in single-disk, RAM-constrained VM env.
          type = "gpt";
          partitions = {
            boot = {
              size = "8M";
              type = "EF02"; # for grub MBR
            };
            ESP = {
              size = "512M";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            swap = {
              size = "8G";
              content = {
                type = "swap";
                discardPolicy = "once";
              };
            };
            persistence = {
              size = "1G";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/persistent";
                mountOptions = [ "noatime" ];
              };
            };
            nix = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/nix";
                mountOptions = [ "noatime" ];
              };
            };
          };
        };
      };
    };
    nodev = {
      # from https://github.com/nix-community/disko/issues/1089
      "/" = {
        device = "none";
        fsType = "tmpfs";
        mountpoint = "/";
        mountOptions = [
          "defaults"
          "size=2G" # out of 4GB RAM
          "mode=755" # only root can write to those files
        ];
      };
    };
  };

  environment.systemPackages = with pkgs; [
    cloudflared
  ];

  sops.secrets.cloudflare-tunnel-comicslate = {
    # This is the file generated by "cloudflared tunnel create comicslate".
    sopsFile = secrets/cloudflare-tunnel-comicslate.json.bin;
    format = "binary";
  };
  sops.secrets."cloudflare-tunnel-cert" = {
    # This is the cert.pem obtained from "cloudflared tunnel login". It is
    # required to declaratively set up the tunnel (below), and it does have
    # write access to tunnels API.
    sopsFile = secrets/cloudflare-tunnel-cert.pem;
    # Place the file for "cloudflared" tool to find, if needed to be used from
    # command line (e.g. "cloudflared tunnel list").
    path = "/root/.cloudflared/cert.pem";
    format = "binary";
  };

  fileSystems."/var/www" = {
    device = "/dev/disk/by-id/scsi-0HC_Volume_108002512";
    fsType = "ext4";
    options = [
      "nofail"
      "noatime"
    ];
  };

  # The pre-migration volume stays mounted read-only until it has been
  # inspected and destroyed; remove this entry afterwards.
  fileSystems."/var/www-old" = {
    device = "/dev/disk/by-id/scsi-0HC_Volume_103973620";
    fsType = "ext4";
    options = [
      "ro"
      "nofail"
    ];
  };

  nixpkgs.config.allowUnfree = true; # for google-chrome

  # Partial-encrypted JSON: every value is encrypted, keys stay visible in
  # git. key = "" writes the whole decrypted document out as the secret file.
  sops.secrets.comicsbot-config = {
    sopsFile = secrets/comicsbot-config.json;
    format = "json";
    key = "";
    owner = "wwwrun";
    mode = "0400";
  };

  systemd.services.comicsbot = {
    description = "comics renderer";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      User = "wwwrun";
      # Group = "wwwrun";

      # The wiki owns data/media (dokuwiki:nginx, 2770 setgid); render
      # output lands there through the setgid group. A permissive umask
      # keeps those files group-writable so the wiki and future runs
      # can still overwrite them, like when Apache and comicsbot shared
      # one user.
      Umask = "0007";

      # Restart automatically if it crashes
      Restart = "always";
      RestartSec = "10s";

      # Basic hardening (Optional but recommended)
      ProtectSystem = "full";
      PrivateTmp = true;

      ExecStart = "${lib.getExe pkgs.comicsbot}";
    };

    environment = {
      CHROME_EXECUTABLE_PATH = lib.getExe pkgs.google-chrome;
      COMICSBOT_CONFIG = config.sops.secrets.comicsbot-config.path;
    };
  };

  services.cloudflared = {
    enable = true;
    certificateFile = config.sops.secrets."cloudflare-tunnel-cert".path;
    tunnels = {
      "comicslate" = {
        credentialsFile = config.sops.secrets.cloudflare-tunnel-comicslate.path;
        edgeIPVersion = "6";
        ingress = {
          # Remember to create a proxied CNAME to "<tunnelid>.cfargotunnel.com",
          # e.g. automatically using
          # $ cloudflared tunnel route dns <tunnel-name> <dns-record>
          # i.e.
          # $ cloudflared tunnel route dns comicslate web2.comicslate.org
          "comicslate.org" = "http://localhost:80";
          "admin.comicslate.org" = "http://localhost:80";
          "app.comicslate.org" = "http://localhost:80";
          "osp.dget.cc" = "http://localhost:80";

          # Create an Application for browser based access without installing
          # "cloudflared" on the client.
          "smith-ssh.comicslate.org" = "ssh://localhost:22";
          # TODO: smith.comicslate.org, and use IP address for emergency
          # reachability only.
          # This is not working at all, neither web nor command line. Why?
          # Check out https://developers.cloudflare.com/cloudflare-one/tutorials/gitlab/
        };
        default = "http_status:404";
        # TODO for QUIC:
        # sysctl -w net.core.rmem_max=7500000
        # sysctl -w net.core.wmem_max=7500000
      };
    };
  };

  services.openssh.settings.Macs = lib.mkAfter [
    # Current defaults:
    "hmac-sha2-512-etm@openssh.com"
    "hmac-sha2-256-etm@openssh.com"
    "umac-128-etm@openssh.com"
    # Added for cloudflare SSH browser rendering:
    "hmac-sha2-256"
  ];
  services.openssh.extraConfig = ''
    Match Address 127.0.0.1
      # Enable password authentication over cloudflared tunnel, which is already
      # secured by Cloudflare login.
      PasswordAuthentication yes
  '';

  sops.secrets.nullmailer-remotes = {
    sopsFile = secrets/nullmailer-remotes.bin;
    format = "binary";
    owner = "nullmailer";
  };
  services.nullmailer = {
    enable = true;
    config = {
      adminaddr = "dot.doom@gmail.com";
      defaulthost = "comicslate.org";
    };
    remotesFile = config.sops.secrets.nullmailer-remotes.path;
  };

  sops.secrets.discord-bot = {
    sopsFile = secrets/discord-bot.env;
    format = "dotenv";
  };
  virtualisation.podman.enable = true;
  virtualisation.oci-containers.containers = {
    # TODO: https://github.com/VioletCranberry/discord-rss-bot
    monitorss = {
      image = "docker.io/synzen/monitorss:latest";
      volumes = [
        "/var/www/.htsecure/Discord.RSS:/data"
      ];
      environmentFiles = [ config.sops.secrets.discord-bot.path ];
      environment = {
        DRSS_DATABASE_URI = "/data";
      };
    };
  };

  fileSystems.${persistenceCommon}.neededForBoot = true;
  environment.persistence.${persistenceCommon} = {
    # https://nixos.org/manual/nixos/stable/#sec-nixos-state
    directories = [
      "/var/lib/nixos" # auto-generated UID and GID maps
      "/var/lib/systemd" # timers, random seed, clock sync etc
      "/var/lib/containers" # podman: rss bot
    ];
    files = [
      "/etc/machine-id"
      "/etc/ssh/ssh_host_ed25519_key"
    ];
  };

  /*
    fonts = {
      fontDir.enable = true;
      packages = with pkgs; [
        carlito # Chrome OS equivalent to Calibri
        caladea # Chrome OS equivalent to Cambria
        google-fonts
      ];

      fontconfig = {
        enable = true;
        localConf = ''
          <!-- Enable subpixel rendering -->
          <match target="font">
            <edit mode="assign" name="rgba" ><const>rgb</const></edit>
          </match>
          <!-- Subpixel rendering doesn't work with hinting -->
          <match target="font">
            <edit mode="assign" name="hinting"><bool>false</bool></edit>
          </match>

          <match target="font">
            <edit mode="assign" name="antialias"><bool>true</bool></edit>
          </match>

          <match target="font">
            <edit mode="assign" name="lcdfilter"><const>lcddefault</const></edit>
          </match>
        '';

        defaultFonts = {
          sansSerif = [
            "Arimo"
            "Carlito"
            "Liberation Sans"
            "DejaVu Sans"
          ];
          serif = [
            "Tinos"
            "Caladea"
            "Liberation Serif"
            "DejaVu Serif"
          ];
          monospace = [
            "Cousine"
            "Liberation Mono"
            "DejaVu Sans Mono"
          ];
        };
      };
    };
  */

  sops.secrets.webdav-password = {
    sopsFile = secrets/webdav-password.bin;
    format = "binary";
    owner = "nginx";
  };

  services.logrotate.settings = {
    "/var/www/.htsecure/log/*.log" = {
      daily = true;
      minsize = "5M";
      missingok = true;
      # The directory is root:nginx 2770; logrotate refuses to touch
      # files in a non-root-writable group unless told who to act as.
      su = "root nginx";
      rotate = 9;
      compress = true;
      delaycompress = true;
      notifempty = true;
      nocreate = true;
      sharedscripts = true;

      postrotate = ''
        ${pkgs.systemd}/bin/systemctl kill --kill-whom=main --signal=USR1 nginx.service || true
        # php-fpm reopens its error log on USR2; a missing pool must
        # not fail the rotation.
        ${pkgs.systemd}/bin/systemctl reload phpfpm-dokuwiki-comicslate.org.service || true
      '';
    };
  };

  # The Apache-era logs of these two vhosts are wwwrun-owned; the
  # unprivileged nginx config test (and later the worker) needs to
  # open them. tmpfiles "f" re-owns them once per activation.
  services.journald.settings.Journal.Storage = "volatile";

  system.autoUpgrade = {
    # systemctl start nixos-upgrade
    enable = true;
    flake = "github:dotdoom/comicslate#${config.networking.hostName}";

    dates = "06:30";
    allowReboot = true; # Reboot often! Keeps things clean due to impermanence.
    rebootWindow = {
      lower = "06:25";
      upper = "07:30"; # Do not reboot if an upgrade took longer than this.
    };
  };

  systemd.tmpfiles.rules = [
    # comicsbot seeds its web-editable render.js here on first start.
    "d /var/www/.htsecure/comicsbot 0755 wwwrun wwwrun -"
    # The Apache-era logs of these two vhosts are wwwrun-owned; the
    # unprivileged nginx config test (and later the worker) needs to
    # open them. tmpfiles "f" re-owns them once per activation.
    "f /var/www/.htsecure/log/admin.comicslate.org.access.log 0664 nginx nginx -"
    "f /var/www/.htsecure/log/app.comicslate.org.access.log 0664 nginx nginx -"
    "f /var/www/.htsecure/log/osp.dget.cc.access.log 0664 nginx nginx -"
  ];

  # The default soft limit of 1024 is hit as soon as traffic picks up, and
  # requests then fail with "(24)Too many open files".
  # (nginx and the wiki pool LimitNOFILE are set by the site module.)
  services.nginx.additionalModules = [ pkgs.nginxModules.dav ];

  # dav-ext wants its lock zone declared once in http context.
  services.nginx.commonHttpConfig = "dav_ext_lock_zone zone=davlock:10m;";

  # WebDAV over the whole volume, as the old Apache vhost served it.
  # Writes land with the nginx worker's primary group; the cutover
  # re-groups the tree so both wwwrun's jobs and the wiki share it.
  services.nginx.virtualHosts."admin.comicslate.org" = {
    root = "/var/www";
    basicAuthFile = config.sops.secrets.webdav-password.path;
    extraConfig = ''
      access_log /var/www/.htsecure/log/admin.comicslate.org.access.log combined;
      dav_methods PUT DELETE MKCOL COPY MOVE;
      dav_ext_methods PROPFIND OPTIONS LOCK UNLOCK;
      dav_ext_lock zone=davlock;
      create_full_put_path on;
      dav_access user:rw group:rw all:r;
      autoindex on;
    '';
  };

  services.nginx.virtualHosts."app.comicslate.org" = {
    locations."/" = {
      proxyPass = "http://127.0.0.1:8081";
      recommendedProxySettings = true;
    };
    extraConfig = ''
      access_log /var/www/.htsecure/log/app.comicslate.org.access.log combined;
    '';
  };

  services.nginx.virtualHosts."osp.dget.cc" = {
    root = "/var/www/osp.dget.cc";
    extraConfig = ''
      access_log /var/www/.htsecure/log/osp.dget.cc.access.log combined;
    '';
  };

  systemd.services.archives = {
    description = "Backup and rotation of comicslate archives";
    startAt = "daily";
    path = [ pkgs.p7zip ];
    unitConfig.OnFailure = [ "notify-failed@%n.service" ];
    serviceConfig = {
      User = "wwwrun";
      Type = "oneshot";
    };

    script = ''
      set -eu

      ARCHIVES_ROOT="/var/www/.htsecure/archives"
      TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')

      mkdir -p "$ARCHIVES_ROOT"

      7zr a "$ARCHIVES_ROOT/pages_$TIMESTAMP.7z" \
          /var/www/comicslate.org/data/pages

      7zr a "$ARCHIVES_ROOT/meta_$TIMESTAMP.7z" \
          /var/www/comicslate.org/data/meta

      find "$ARCHIVES_ROOT" -type f -name '*.7z' -mtime +30 -delete
    '';
  };

  systemd.services.cleanup = {
    description = "Cleanup unused and stale files";
    startAt = "daily";
    path = [
      pkgs.findutils
      pkgs.gawk
      pkgs.coreutils-full
    ];
    unitConfig.OnFailure = [ "notify-failed@%n.service" ];
    serviceConfig = {
      User = "wwwrun";
      Type = "oneshot";
    };

    script = ''
      set -eu

      echo "Removing old rendered versions..."
      find /var/www/comicslate.org/data/media/u \
        -type f \
        -name "*@*.webp" \
        -print0 | \
      gawk -v RS='\0' '
        match($0, /^(.*)@([0-9]+)[.]webp$/, parts) {
          prefix = parts[1]         # The prefix, e.g., /var/www/data/u/sci-fi/freefall/1234
          timestamp = parts[2] + 0  # The timestamp, converted to a number

          if (prefix in newest_ts) {
            if (timestamp > newest_ts[prefix]) {
              printf "%s\0", newest_file[prefix]
              newest_ts[prefix] = timestamp
              newest_file[prefix] = $0
            } else {
              printf "%s\0", $0
            }
          } else {
            newest_ts[prefix] = timestamp
            newest_file[prefix] = $0
          }
        }' | xargs -0 rm -v

        echo "Removing stale cache files..."
        find /var/www/comicslate.org/data/cache \
          -type f \
          -mtime +90 \
          -print \
          -delete

        df -h /var/www
    '';
  };

  # Doesn't matter with impermanence, and better to know that on
  # each deploy rather than reboot.
  # The httpd module used to create wwwrun, which ran the renderer and
  # the maintenance timers (archives/cleanup). Those jobs now share the
  # wiki state tree with the engine (user dokuwiki, primary group
  # nginx), so wwwrun joins that group; uid/gid stay 54 so the rsynced
  # .htsecure tree needs no re-ownership.
  users.users.wwwrun = {
    uid = config.ids.uids.wwwrun;
    isSystemUser = true;
    group = "wwwrun";
    extraGroups = [ "nginx" ];
  };
  users.groups.wwwrun.gid = config.ids.gids.wwwrun;

  users.mutableUsers = false;

  system.stateVersion = "25.11";
}
