#!/bin/bash
# AppImage universal do Linda, a partir dos pacotes .deb publicados.
#
# Rode como root num container do Debian 13 (trixie) — a mesma distribuição
# para a qual os pacotes são construídos:
#
#   docker run --rm -v "$PWD:/src" -v "$PWD/dist:/out" debian:trixie \
#       bash /src/packaging/appimage/build-appimage.sh /out
#
# Etapas: baixa os .deb da release "linda" de ohackercego/linda (nomes fixos),
# instala-os (o apt resolve todas as dependências de runtime dentro da imagem),
# monta o AppDir com o runtime Python e os dados que o leitor precisa, coleta
# as bibliotecas compartilhadas com o linuxdeploy, gera o AppImage com o
# appimagetool e roda um teste de fumo com --help.
#
# O AppImage não depende das versões de ICU, GTK, espeak-ng, liblouis ou
# wxPython da distribuição anfitriã — tudo vem de dentro da imagem. O piso de
# compatibilidade é o glibc do container (Debian 13: 2.41).
set -euo pipefail

OUT="${1:-/out}"
export DEBIAN_FRONTEND=noninteractive
RELEASE_BASE="https://github.com/ohackercego/linda/releases/download/linda"

log() { printf '== %s\n' "$*"; }

log "instalando ferramentas básicas (curl, dpkg-dev)"
apt-get update -qq
apt-get install -y -qq --no-install-recommends curl ca-certificates dpkg-dev

log "baixando os .deb publicados (build Debian 13, nomes fixos)"
curl -fsSL -o /tmp/linda_amd64.deb "$RELEASE_BASE/linda_amd64.deb"
curl -fsSL -o /tmp/linda-python_amd64.deb "$RELEASE_BASE/linda-python_amd64.deb"

log "instalando os pacotes (o apt resolve as dependências dentro do trixie)"
apt-get install -y -qq --no-install-recommends \
  /tmp/linda-python_amd64.deb /tmp/linda_amd64.deb \
  file binutils patchelf squashfs-tools desktop-file-utils python3-cffi

APP=/tmp/AppDir
MA=$(dpkg-architecture -qDEB_HOST_MULTIARCH)
PYBIN=$(ls /usr/bin/python3.[0-9]* 2>/dev/null | grep -E 'python3\.[0-9]+$' | sort -V | tail -1 || true)
PYBIN="${PYBIN:-/usr/bin/python3}"
PYV=${PYBIN##*python3}
log "python: $PYBIN, multiarch: $MA"

log "montando o AppDir"
rm -rf "$APP"
mkdir -p "$APP/usr/bin" "$APP/usr/lib"
dpkg-deb -x /tmp/linda_amd64.deb "$APP"
dpkg-deb -x /tmp/linda-python_amd64.deb "$APP"

# Runtime Python: interpretador, biblioteca padrão e dist-packages (as
# dependências Python do Linda, instaladas pelo apt acima)
cp -a "$PYBIN" "$APP/usr/bin/"
if [ -d "/usr/lib/python3$PYV" ] && [ "/usr/lib/python3$PYV" != "/usr/lib/python3" ]; then
  cp -a "/usr/lib/python3$PYV" "$APP/usr/lib/"
fi
mkdir -p "$APP/usr/lib/python3"
cp -a /usr/lib/python3/dist-packages "$APP/usr/lib/python3/"

# Também espalha os pacotes Python para site-packages (onde o Python com
# PYTHONHOME procura), para que o gi, wx e outras dependências sejam encontrados
# exclusivamente dentro do AppDir e nunca do sistema host.
mkdir -p "$APP/usr/lib/python3$PYV/site-packages"
cp -a /usr/lib/python3/dist-packages "$APP/usr/lib/python3$PYV/site-packages/"

# O wxPython traz módulos binários (.so) que o linuxdeploy não detecta
# como dependências (são extensões C importadas dinamicamente). Copia o
# pacote completo para o mesmo diretório dos outros módulos Python do
# linda dentro do AppDir, para que o Python os encontre no runtime.
if [ -d "/usr/lib/$MA/linda/python/wx" ]; then
  mkdir -p "$APP/usr/lib/$MA/linda/python"
  cp -a "/usr/lib/$MA/linda/python/wx" "$APP/usr/lib/$MA/linda/python/"
fi

# Typelibs GI (pygobject), dados de voz do espeak-ng, tabelas liblouis e CLDR
mkdir -p "$APP/usr/lib/$MA"
cp -a "/usr/lib/$MA/girepository-1.0" "$APP/usr/lib/$MA/" 2>/dev/null || true
cp -a "/usr/lib/$MA/espeak-ng-data" "$APP/usr/lib/$MA/" 2>/dev/null || true
cp -a /usr/share/liblouis "$APP/usr/share/" 2>/dev/null || true
cp -a /usr/share/cldr "$APP/usr/share/" 2>/dev/null || true

# Versão major do ICU presente na imagem (Debian 13: 76)
ICU_LIB=$(ls /usr/lib/$MA/libicuuc.so.*.* 2>/dev/null | head -1 || true)
ICU_MAJOR=$(basename "$ICU_LIB" 2>/dev/null | sed -E 's/libicuuc\.so\.([0-9]+).*/\1/' || echo 0)
log "ICU major: $ICU_MAJOR"

# Ambiente relocável: o leitor localiza as próprias partes a partir do
# $APPDIR (as mesmas variáveis que o rig de testes do projeto usa)
mkdir -p "$APP/usr/lib/linda"
cat > "$APP/usr/lib/linda/appimage-env.sh" <<ENVEOF
# uso: . appimage-env.sh <APPDIR>
_A="\$1"
export PYV=".13"
export LINDA_PRIVATE_MODULES_DIR="\$_A/usr/lib/$MA/linda/python"
export LINDA_ICU_LIB_DIR="\$_A/usr/lib"
export LINDA_ICU_VERSION_MAJOR="$ICU_MAJOR"
export LINDA_CLDR_DIR="\$_A/usr/share/linda/cldr"
export LINDA_VBUF_LIB="\$_A/usr/lib/$MA/linda/libnvdaVbuf.so"
export LINDA_VBUF_ENGINE="\$_A/usr/lib/$MA/linda/libbre_vbuf.so"
export LINDA_PWSINK_LIB="\$_A/usr/lib/$MA/linda/libpwsink.so"
export ESPEAK_DATA_PATH="\$_A/usr/lib/$MA/espeak-ng-data"
export GI_TYPELIB_PATH="\$_A/usr/lib/$MA/girepository-1.0"
export LD_LIBRARY_PATH="\$_A/usr/lib/$MA/linda/python:\$_A/usr/lib:\$_A/usr/lib/$MA\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
export PYTHONPATH="\$_A/usr/lib/python3$PYV:\$LINDA_PRIVATE_MODULES_DIR:\$_A/usr/lib/python3/dist-packages"
export PYTHONHOME="\$_A/usr"
for _t in "\$_A/usr/lib/$MA/linda/python/louis/tables" "\$_A/usr/share/liblouis/tables"; do
  [ -d "\$_t" ] && export LINDA_LOUIS_TABLES_DIR="\$_t" && break
done
if [ -d "\$_A/usr/share/glib-2.0/schemas" ]; then
  export GSETTINGS_SCHEMA_DIR="\$_A/usr/share/glib-2.0/schemas"
fi
ENVEOF

# Ponto de entrada do AppImage
# Nota: NÃO use -I (modo isolado), pois ele ignora PYTHONPATH e o leitor não
# encontra wx/cffi e outros módulos que vivem dentro do AppDir.
cat > "$APP/AppRun" <<RUNEOF
#!/bin/sh
SELF=\$(readlink -f "\$0")
APPDIR=\$(dirname "\$SELF")
. "\$APPDIR/usr/lib/linda/appimage-env.sh" "\$APPDIR"
exec "\$APPDIR$PYBIN" -B "\$APPDIR/usr/share/linda/linda.py" "\$@"
RUNEOF
chmod +x "$APP/AppRun"

# O launcher empacotado traz caminhos absolutos do sistema de build;
# reescrevê-lo para localizar tudo relativo ao AppImage
{
  echo '#!/bin/sh'
  echo 'DIR=$(dirname "$(readlink -f "$0")")'
  echo 'APPDIR=$(dirname "$(dirname "$DIR")")'
  echo '. "$APPDIR/usr/lib/linda/appimage-env.sh" "$APPDIR"'
  echo "exec \"\$APPDIR$PYBIN\" -B \"\$APPDIR/usr/share/linda/linda.py\" \"\$@\""
} > "$APP/usr/bin/linda"
chmod +x "$APP/usr/bin/linda"

# Entrada desktop e ícone: o .desktop do projeto não traz Icon= e o pacote
# não instala ícone nenhum; o linuxdeploy exige Icon= no desktop file para
# empacotar o AppImage. O linuxdeploy procura o ícone apenas em
# usr/share/pixmaps e usr/share/icons/hicolor/*/apps (não na raiz).
TREE_DESKTOP="$APP/usr/share/applications/linda.desktop"
grep -q '^Icon=' "$TREE_DESKTOP" || printf 'Icon=linda\n' >> "$TREE_DESKTOP"
ICON=$(find "$APP/usr/share/icons" "$APP/usr/share/pixmaps" -iname 'linda*' -type f 2>/dev/null | head -1 || true)
if [ -z "$ICON" ]; then
  log "o pacote não traz ícone — gerando um simples com PIL"
  APP="$APP" "$PYBIN" - <<'PYEOF'
import os
from PIL import Image, ImageDraw
img = Image.new("RGBA", (256, 256), (0, 0, 0, 0))
d = ImageDraw.Draw(img)
d.rounded_rectangle([8, 8, 248, 248], radius=48, fill=(26, 35, 50, 255))
cor = (127, 180, 232, 255)
d.polygon([(70, 100), (100, 100), (135, 65), (135, 191), (100, 156), (70, 156)], fill=cor)
d.arc([120, 80, 190, 176], start=-55, end=55, fill=cor, width=10)
d.arc([140, 55, 225, 201], start=-55, end=55, fill=cor, width=10)
img.save(os.path.join(os.environ["APP"], "linda.png"))
PYEOF
  ICON="$APP/linda.png"
  # espalhe o ícone gerado pelos únicos lugares que o linuxdeploy varre
  mkdir -p "$APP/usr/share/pixmaps" "$APP/usr/share/icons/hicolor/256x256/apps"
  cp -f "$ICON" "$APP/usr/share/pixmaps/linda.png"
  cp -f "$ICON" "$APP/usr/share/icons/hicolor/256x256/apps/linda.png"
fi
cp -f "$ICON" "$APP/.DirIcon"

# Esquemas GSettings (o GTK os lê; compila se houver compilador disponível)
if [ -d /usr/share/glib-2.0/schemas ]; then
  mkdir -p "$APP/usr/share/glib-2.0"
  cp -a /usr/share/glib-2.0/schemas "$APP/usr/share/glib-2.0/"
  if command -v glib-compile-schemas >/dev/null 2>&1; then
    glib-compile-schemas "$APP/usr/share/glib-2.0/schemas" || true
  fi
fi

log "coletando bibliotecas compartilhadas (linuxdeploy)"
curl -fsSL -o /tmp/linuxdeploy \
  https://github.com/linuxdeploy/linuxdeploy/releases/latest/download/linuxdeploy-x86_64.AppImage
curl -fsSL -o /tmp/appimagetool \
  https://github.com/AppImage/appimagetool/releases/latest/download/appimagetool-x86_64.AppImage
chmod +x /tmp/linuxdeploy /tmp/appimagetool
/tmp/linuxdeploy --appimage-extract-and-run --appdir "$APP" --desktop-file "$TREE_DESKTOP"

VER=$(dpkg-query -W -f='${Version}' linda)
log "gerando o AppImage (Linda-$VER-x86_64.AppImage)"
ARCH=x86_64 /tmp/appimagetool --appimage-extract-and-run "$APP" \
  "$OUT/Linda-$VER-x86_64.AppImage"
ls -la "$OUT"

log "teste de fumo: o leitor deve responder --help de dentro da imagem"
cd "$OUT"
chmod +x Linda-*.AppImage
if ./Linda-*.AppImage --appimage-extract-and-run --help >/tmp/help.out 2>&1; then
  echo "SMOKE OK"
  head -5 /tmp/help.out
else
  echo "teste de fumo falhou:"
  cat /tmp/help.out
  exit 1
fi
