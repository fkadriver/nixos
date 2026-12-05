{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

let
  cfg = config.my.printing;

  fontPkgs = with pkgs; [
    eb-garamond
    libre-baskerville
    oldstandard
    junicode
    inter
    source-sans
  ];

  # Single directory of symlinks for FreeCAD Draft→ShapeString font browsing.
  freecadFontDir = pkgs.runCommand "freecad-print-fonts" {} ''
    mkdir -p "$out"
    for pkg in ${lib.concatStringsSep " " fontPkgs}; do
      if [ -d "$pkg/share/fonts" ]; then
        find "$pkg/share/fonts" -type f \( -name "*.ttf" -o -name "*.otf" \) -exec ln -s {} "$out" \;
      fi
    done
  '';

  bosl2 = pkgs.fetchFromGitHub {
    owner = "BelfrySCAD";
    repo = "BOSL2";
    rev = "881947c32a28fa68049b518dcc1e73202bfc2c7c";
    hash = "sha256-0qy9WX7lhiVoY5Jv5pdXHOMXf6QfnrEJ5XHzv5B2Skk=";
  };

  generatePlateScript = pkgs.writeShellScriptBin "generate-font-plate" ''
    set -euo pipefail

    TEXT="$1"
    if [ -z "$TEXT" ]; then
      TEXT="Scott ♥ Steph"
    fi  

    WORKDIR="$HOME/.cache/font-test-plate"
    mkdir -p "$WORKDIR"
    cd "$WORKDIR"

    # Build a unique list of installed font families
    ${pkgs.fontconfig}/bin/fc-list : family | cut -d, -f1 | sort -u > all_fonts.txt

    # Filter to a "known-good for 3D" subset by default. You can tweak this regex.
    REGEX="Roboto|Lato|Open Sans|Montserrat|Work Sans|Oswald|Archivo|Raleway|Orbitron|Garamond|Baskerville|Old Standard|OldStandard|Junicode|Inter|Source Sans|Noto Sans|DejaVu"

    echo "fonts = [" > fonts.scad
    grep -E "$REGEX" all_fonts.txt | sed 's/"/\\"/g; s/.*/"&",/' >> fonts.scad || true
    echo "];" >> fonts.scad

    # Escape any double quotes in user text for OpenSCAD
    SAFE_TEXT=$(printf "%s" "$TEXT" | sed 's/"/\\"/g')
    echo "sample_text = \"$SAFE_TEXT\";" >> fonts.scad

    cat > font_plate.scad << 'EOF'
include <fonts.scad>

plate_width = 220;
plate_height = 220;
plate_thickness = 2;

text_height = 1.2;
label_height = 0.6;
font_size = 10;
label_size = 5;

cols = 2;
rows = ceil(len(fonts) / cols);

cell_w = plate_width / cols;
cell_h = plate_height / rows;

padding = 6;

module base_plate() {
  cube([plate_width, plate_height, plate_thickness], center=false);
}

module font_cell(f, idx) {
  col = idx % cols;
  row = floor(idx / cols);

  x = col * cell_w;
  y = plate_height - (row+1)*cell_h;

  translate([x + padding, y + padding, plate_thickness]) {
    linear_extrude(text_height)
      text(sample_text, size=font_size, font=f, halign="left", valign="baseline");

    translate([0, font_size + 3, 0])
      linear_extrude(label_height)
        text(f, size=label_size, font="Noto Sans", halign="left", valign="baseline");
  }
}

union() {
  base_plate();
  for (i = [0 : len(fonts)-1]) font_cell(fonts[i], i);
}
EOF

    ${pkgs.openscad}/bin/openscad -o font_plate.stl font_plate.scad
    echo "Generated: $WORKDIR/font_plate.stl"
  '';

  generateKeychainsScript = pkgs.writeShellScriptBin "generate-font-keychains" ''
    set -euo pipefail

    TEXT="$1"
    if [ -z "$TEXT" ]; then
      TEXT="Scott ♥ Steph"
    fi

    WORKDIR="$HOME/.cache/font-keychains"
    mkdir -p "$WORKDIR"
    cd "$WORKDIR"

    ${pkgs.fontconfig}/bin/fc-list : family | cut -d, -f1 | sort -u > all_fonts.txt
    REGEX="Roboto|Lato|Open Sans|Montserrat|Work Sans|Oswald|Archivo|Raleway|Orbitron|Garamond|Baskerville|Old Standard|OldStandard|Junicode|Inter|Source Sans|Noto Sans|DejaVu"
    grep -E "$REGEX" all_fonts.txt > fonts.txt || true

    if [ ! -s fonts.txt ]; then
      echo "No fonts matched REGEX. Edit REGEX in the script or install fonts, then retry."
      exit 1
    fi

    SAFE_TEXT=$(printf "%s" "$TEXT" | sed 's/"/\\"/g')

    i=0
    while IFS= read -r font; do
      safe_font=$(printf "%s" "$font" | tr ' /' '__' | tr -cd '[:alnum:]_-.')
      scad=$(printf "keychain_%03d_%s.scad" "$i" "$safe_font")
      stl=$(printf "keychain_%03d_%s.stl" "$i" "$safe_font")

      cat > "$scad" << EOF
tag_w = 70;
tag_h = 22;
tag_t = 2.4;

emboss_h = 1.2;
hole_r = 2.4;
corner_r = 3;

module rounded_rect(w,h,r) {
  hull() {
    translate([r, r, 0]) cylinder(h=0.01, r=r);
    translate([w-r, r, 0]) cylinder(h=0.01, r=r);
    translate([r, h-r, 0]) cylinder(h=0.01, r=r);
    translate([w-r, h-r, 0]) cylinder(h=0.01, r=r);
  }
}

difference() {
  linear_extrude(tag_t)
    rounded_rect(tag_w, tag_h, corner_r);

  translate([8, tag_h/2, -1])
    cylinder(h=tag_t+2, r=hole_r);
}

translate([12, tag_h/2, tag_t])
  linear_extrude(emboss_h)
    text("$SAFE_TEXT", size=9, font="$font", halign="left", valign="center");
EOF

      ${pkgs.openscad}/bin/openscad -o "$stl" "$scad"
      i=$((i+1))
    done < fonts.txt

    echo "Generated $i keychains in $WORKDIR"
  '';

  # Shell function for activation scripts: `userDir a/b/c` makes
  # /home/scott/a/b/c, with every level owned by scott (see below).
  userDirFn = ''
    userDir() {
      local d=/home/scott part
      local IFS=/
      for part in $1; do
        d="$d/$part"
        [ -d "$d" ] || mkdir "$d"
        chown scott:users "$d"
      done
    }
  '';

  orcaLinkScript = ''
    ${userDirFn}
    REPO="/home/scott/git/orca-settings"
    ORCA_DIR="/home/scott/.config/OrcaSlicer"
    if [ -d "$REPO" ]; then
      userDir .config/OrcaSlicer
      if [ ! -L "$ORCA_DIR/user" ]; then
        if [ -e "$ORCA_DIR/user" ]; then
          mv "$ORCA_DIR/user" "$ORCA_DIR/user.bak-$(date +%Y%m%d%H%M%S)"
        fi
        ln -sfn "$REPO" "$ORCA_DIR/user"
        chown -h scott:users "$ORCA_DIR/user" 2>/dev/null || true
      fi
    fi

    # Every orca-settings preset inherits from Creality's Ender-3 V3 KE
    # system profile; if first-run setup didn't enable that printer, Orca
    # silently hides them all (airbook, 2026-12-05). Enable it in an existing
    # OrcaSlicer.conf (the wizard creates the file on first launch, so a fresh
    # host is fixed at the next boot/rebuild). Skipped while Orca is running,
    # since it rewrites the conf on exit. presets.machine is only set when the
    # model is added, so a later printer choice is left alone.
    CONF="$ORCA_DIR/OrcaSlicer.conf"
    if [ -d "$REPO" ] && [ -f "$CONF" ] \
        && ! ${pkgs.procps}/bin/pgrep -u scott -f orca-slicer >/dev/null; then
      JQ=${pkgs.jq}/bin/jq
      if $JQ -e '.' "$CONF" >/dev/null 2>&1 && ! $JQ -e \
          '(.models // []) | any(.vendor == "Creality" and .model == "Creality Ender-3 V3 KE")' \
          "$CONF" >/dev/null; then
        if $JQ '.models = ([{model: "Creality Ender-3 V3 KE",
                             nozzle_diameter: "0.2;0.4;0.6;0.8",
                             vendor: "Creality"}] + (.models // []))
                | .presets.machine = "Creality Ender-3 V3 KE 0.4 nozzle_Office"' \
            "$CONF" > "$CONF.nixtmp"; then
          cp "$CONF" "$CONF.bak-$(date +%Y%m%d%H%M%S)"
          mv "$CONF.nixtmp" "$CONF"
          chown scott:users "$CONF" "$CONF".bak-* 2>/dev/null || true
        else
          rm -f "$CONF.nixtmp"
        fi
      fi
    fi
  '';
in
{
  options.my.printing = {
    enable = lib.mkEnableOption "3D printing tools";

    fonts.enable = lib.mkEnableOption "Install slicer-safe emboss fonts";

    repairTools = lib.mkEnableOption "SVG/STL repair & text preparation tools";

    generateTestArtifacts = lib.mkEnableOption ''
      Install generators for 3D-print font test artifacts:
      - generate-font-plate: one big multi-font emboss plate (STL)
      - generate-font-keychains: one keychain STL per font
    '';
  };

  config = lib.mkIf cfg.enable {

    # Core modeling / slicing
    environment.systemPackages =
      (with pkgs; [
        freecad
        openscad
        orca-slicer
        blender
        meshlab
        solvespace
        f3d
      ])
      ++ lib.optionals cfg.repairTools (with pkgs; [
        inkscape
        potrace
        fontforge
        freetype
      ])
      ++ lib.optionals cfg.generateTestArtifacts [
        generatePlateScript
        generateKeychainsScript
      ];

    fonts.packages = lib.mkIf cfg.fonts.enable fontPkgs;

    # Stable path for FreeCAD Draft→ShapeString font browsing
    environment.etc."freecad/fonts".source = lib.mkIf cfg.fonts.enable freecadFontDir;

    # Install BOSL2 library to OpenSCAD user libraries directory.
    # Re-pointed whenever the target differs (not just when missing): the old
    # "only if not already a symlink" guard left the link on the previous
    # store path after a rev bump, which then dangled once GC removed it.
    # The store path stays alive because it's referenced from this script.
    #
    # These run as root, so a plain `mkdir -p` makes every missing parent
    # root-owned. On a fresh install that was ~/.local/share itself, which
    # then broke anything else writing there (Heroic's umu-launcher, so
    # MTGA wouldn't start on airbook). userDir creates each level as scott
    # and also repairs levels an earlier root mkdir left behind.
    system.activationScripts.openscadBosl2 = {
      deps = [ "users" ];
      text = ''
        ${userDirFn}
        OPENSCAD_LIB="/home/scott/.local/share/OpenSCAD/libraries"
        userDir .local/share/OpenSCAD/libraries
        if [ "$(readlink "$OPENSCAD_LIB/BOSL2" 2>/dev/null)" != "${bosl2}" ]; then
          rm -rf "$OPENSCAD_LIB/BOSL2"
          ln -sfn ${bosl2} "$OPENSCAD_LIB/BOSL2"
          chown -h scott:users "$OPENSCAD_LIB/BOSL2" 2>/dev/null || true
        fi
      '';
    };

    # Symlink orca-settings repo as OrcaSlicer user config. Runs at activation
    # and again after git-repos.service: on a fresh host the repo is cloned by
    # that service *after* activation, so the activation pass alone no-ops and
    # OrcaSlicer then creates its own empty user/ dir (airbook, 2026-12).
    # A pre-existing real user/ dir is moved aside, not deleted.
    system.activationScripts.orcaSettings = {
      deps = [ "users" ];
      text = orcaLinkScript;
    };

    systemd.services.orca-settings-link = {
      description = "Link orca-settings repo into OrcaSlicer config";
      after = [ "git-repos.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.coreutils ];
      serviceConfig.Type = "oneshot";
      script = orcaLinkScript;
    };

    services.avahi = {
      enable = true;
      nssmdns4 = true;
    };

    programs.appimage = {
      enable = true;
      binfmt = true;
    };

    users.groups.dialout = {};
  };
}
