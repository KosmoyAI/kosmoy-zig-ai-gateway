{ pkgs, lib, inputs, ... }: {
  name = "kosmoy-zig-ai-gateway";
  infoSections = { biepboop = [ ''kosmoy-zig-ai-gateway'' ]; };

  dotenv = {
    enable = true;
    filename = ".env.development";
  };

  languages = {
    javascript = {
      enable = true;
      npm.enable = true;
    };
    zig = {
      enable = true;
    };
  };

  packages = [
    pkgs.pkg-config
    pkgs.curl
    pkgs.curl.dev
  ];

  env.CURL_INCLUDE_DIR = "${pkgs.curl.dev}/include";
  env.CURL_LIB_DIR = "${pkgs.curl.out}/lib";

  enterShell = ''
    echo 'gateway dev shell loaded (.env.development)'
  '';
}
