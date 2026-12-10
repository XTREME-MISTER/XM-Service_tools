#!/bin/bash
# Lanza update_all.sh desde la app mostrando su salida en pantalla.
# No necesita MiSTerScriptLauncher. Detecta el Main en marcha:
#   - Zaparoo (MiSTer_Zaparoo + servicio Zaparoo Core): le pide a Zaparoo que
#     ejecute el script con ZapScript "**mister.script:update_all.sh", igual que
#     si se lanzara desde el menú Scripts.
#   - MiSTer estándar: vuelve al core del menú, pulsa F9 (con mbc) para activar
#     la terminal de Linux y ejecuta update_all en tty2 con agetty, como hace el
#     menú Scripts.
#   - Degauss (main=degauss/MiSTer_Degauss): pausa el frontend Degauss, ejecuta
#     update_all en su terminal (tty2) y al terminar lo reanuda.
# Si MiSTer.ini tiene fb_terminal=0 no se puede mostrar en pantalla y se ejecuta
# en segundo plano.

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH

# Lanzado desde la app (xmsl manda la salida a /dev/null): guardar traza en un log
if [ ! -t 1 ]; then
    exec >/tmp/launch_update_all.log 2>&1
    echo "#### $(date) launched by pid $PPID"
    set -x
fi

SCRIPTS_DIR=/media/fat/Scripts
UPDATE_ALL_NAME=update_all.sh
UPDATE_ALL=$SCRIPTS_DIR/$UPDATE_ALL_NAME
MBC=/media/fat/xmsl/mbc
MENU_RBF=/media/fat/menu.rbf
MISTER_INI=/media/fat/MiSTer.ini
ZAPAROO_API=http://127.0.0.1:7497/api/v0.1
RUNNER=/tmp/xm_update_all
LOG=/tmp/xm_update_all.log

# Con la barra delante para no coincidir con este mismo script (launch_update_all.sh)
update_all_running() {
    ps | grep -v grep | grep -q "/$UPDATE_ALL_NAME"
}

if update_all_running; then
    echo "#### update_all is currently running => Aborting"
    exit 1
fi

if [ ! -x "$UPDATE_ALL" ]; then
    echo "#### $UPDATE_ALL not found"
    exit 1
fi

# fb_terminal=1 es el valor por defecto si no aparece en MiSTer.ini
# Solo cuenta la sección [MiSTer] (otras secciones son ajustes por core) y
# gana la última aparición, igual que hace el Main.
fb_terminal=1
if [ -f "$MISTER_INI" ]; then
    v=$(tr -d '\r' < "$MISTER_INI" | awk '
        /^[[:space:]]*\[/ { sec = tolower($0); gsub(/[[:space:]]/, "", sec); next }
        sec == "[mister]" && /^[[:space:]]*fb_terminal[[:space:]]*=/ {
            line = $0; sub(/;.*/, "", line); sub(/.*=/, "", line); gsub(/[[:space:]]/, "", line); val = line
        }
        END { print val }')
    [ -n "$v" ] && fb_terminal=$v
fi

run_hidden() {
    echo "#### Running update_all in background (log: $LOG)"
    cd "$SCRIPTS_DIR" && setsid "$UPDATE_ALL" </dev/null >"$LOG" 2>&1 &
}

# ---------------------------------------------------------- Qué Main hay
# El Main lo elige main= en la sección [MiSTer] de MiSTer.ini (por ejemplo
# main=degauss/MiSTer_Degauss o main=zaparoo/MiSTer_Zaparoo). Se mira primero
# el proceso en marcha, porque el ini puede haberse cambiado sin reiniciar, y
# si no se encuentra se usa main= del ini. No se miran otros procesos: el
# servicio Zaparoo Core puede estar instalado aunque el Main sea otro.
main_bin=$(ps | grep -v grep | grep -oE '/MiSTer(_[A-Za-z0-9]+)?( |$)' | head -n1 | tr -d ' ')
main_bin=${main_bin##*/}
if [ -z "$main_bin" ] && [ -f "$MISTER_INI" ]; then
    main_bin=$(tr -d '\r' < "$MISTER_INI" | awk '
        /^[[:space:]]*\[/ { sec = tolower($0); gsub(/[[:space:]]/, "", sec); next }
        sec == "[mister]" && /^[[:space:]]*main[[:space:]]*=/ {
            line = $0; sub(/;.*/, "", line); sub(/^[^=]*=/, "", line); gsub(/[[:space:]]/, "", line); val = line
        }
        END { print val }')
    main_bin=${main_bin##*/}
fi
case "$main_bin" in
    *[Dd]egauss*) FRONTEND=degauss ;;
    *[Zz]aparoo*) FRONTEND=zaparoo ;;
    *)            FRONTEND=mister ;;
esac
echo "#### Main: ${main_bin:-MiSTer} => $FRONTEND"

# ---------------------------------------------------------------- Degauss
# Con main=degauss/MiSTer_Degauss el frontend Degauss corre en tty2 como un
# script del Main: el Main ya tiene la terminal de Linux activa en tty2 y el
# frontend dibuja encima en modo gráfico (KD_GRAPHICS). No se puede usar el
# camino estándar: chvt no funciona con la consola en modo gráfico, y si se
# cierra Degauss el Main ignora el F9 que manda mbc.
# Así que no se cierra: se pausa el frontend (SIGSTOP), se pide al Main que
# pase la terminal a modo script ("fb_degauss <id> script", el mismo comando
# que usaban las versiones antiguas de Degauss para lanzar scripts), se pone
# tty2 en modo texto y se ejecuta update_all ahí. Al terminar se deshace todo
# en orden inverso y Degauss sigue donde estaba.
degauss_frontend_pids() {
    ps | grep -v grep | grep -E '/degauss --config' | awk '{print $1}'
}

# Pide al Main el modo de la terminal de Degauss ($1 = script o frontend) y
# espera su respuesta en /tmp/degauss-terminal-<id>.status
fb_degauss() {
    local token=$((100000000 + RANDOM * 20000 + RANDOM % 20000)) i
    local status=/tmp/degauss-terminal-$token.status
    rm -f "$status"
    echo "fb_degauss $token $1" > /dev/MiSTer_cmd
    for i in 1 2 3 4 5; do
        sleep 1
        if [ -f "$status" ]; then
            echo "#### fb_degauss $1: $(cat "$status")"
            rm -f "$status"
            return 0
        fi
    done
    echo "#### fb_degauss $1: no answer"
    return 1
}

SKIP_MENU_LOAD=0
if [ "$FRONTEND" = degauss ]; then
    echo "#### Degauss detected"
    if [ "$fb_terminal" = "0" ]; then
        run_hidden
        exit 0
    fi

    pids=$(degauss_frontend_pids)
    if [ -z "$pids" ]; then
        # Hay un core cargado o Degauss está cerrado: al cargar el menú el
        # Main abre Degauss.
        rbf=$(ps | grep -v grep | grep -oE '/MiSTer_Degauss [^ ]+\.rbf' | head -n1 | sed 's/.* //')
        if [ -n "$rbf" ]; then
            case "$rbf" in /*) MENU_RBF="$rbf" ;; *) MENU_RBF="/media/fat/$rbf" ;; esac
        elif [ -f /media/fat/degauss/menu.rbf ]; then
            MENU_RBF=/media/fat/degauss/menu.rbf
        fi
        echo "#### Loading menu core ($MENU_RBF)"
        echo "load_core $MENU_RBF" > /dev/MiSTer_cmd
        for i in $(seq 1 15); do
            sleep 1
            pids=$(degauss_frontend_pids)
            [ -n "$pids" ] && break
        done
        [ -n "$pids" ] && sleep 3
    fi
    if [ -z "$pids" ]; then
        echo "#### Degauss frontend not running"
        run_hidden
        exit 0
    fi

    # Cambia el modo de una consola: texto o gráfico (ioctl KDSETMODE)
    cat > /tmp/xm_kdmode.py <<'PY'
import fcntl, os, struct, sys
fd = os.open("/dev/tty%s" % sys.argv[1], os.O_RDWR | os.O_NOCTTY)
get = lambda: struct.unpack("i", fcntl.ioctl(fd, 0x4B3B, b"\0\0\0\0"))[0]
before = get()
fcntl.ioctl(fd, 0x4B3A, 1 if sys.argv[2] == "graphics" else 0)
print("#### tty%s mode: %d -> %d (0=text, 1=graphics)" % (sys.argv[1], before, get()))
PY

    echo "#### Pausing Degauss frontend ($pids)"
    kill -STOP $pids
    saved_stty=$(stty -g < /dev/tty2)
    fb_degauss script
    python3 /tmp/xm_kdmode.py 2 text
    stty sane < /dev/tty2
    printf '\033c' > /dev/tty2

    {
        echo '#!/bin/bash'
        printf 'FE_PIDS=%q\nSAVED_STTY=%q\nUPDATE_ALL=%q\nSCRIPTS_DIR=%q\n' \
            "$pids" "$saved_stty" "$UPDATE_ALL" "$SCRIPTS_DIR"
        declare -f fb_degauss
        cat <<'EOF'
export LC_ALL=en_US.UTF-8
export HOME=/root
cd "$SCRIPTS_DIR"
"$UPDATE_ALL"
echo
echo "Update All finished. Returning to Degauss..."
sleep 5
{
    echo "#### $(date) returning to Degauss"
    stty "$SAVED_STTY" < /dev/tty2
    fb_degauss frontend
    python3 /tmp/xm_kdmode.py 2 graphics
    kill -CONT $FE_PIDS
} >> /tmp/launch_update_all.log 2>&1
EOF
    } > "$RUNNER"
    chmod +x "$RUNNER"

    echo "#### Launching update_all on tty2"
    setsid "$RUNNER" </dev/tty2 >/dev/tty2 2>&1 &
    exit 0
fi

# ---------------------------------------------------------------- Zaparoo
# Envía ZapScript a Zaparoo Core por su API local (JSON-RPC por HTTP POST)
zaparoo_run() {
    local text=$1
    local body="{\"jsonrpc\":\"2.0\",\"id\":\"xm\",\"method\":\"run\",\"params\":{\"text\":\"$text\"}}"
    local resp
    if command -v curl >/dev/null 2>&1; then
        resp=$(curl -s -m 10 -X POST "$ZAPAROO_API" -H "Content-Type: application/json" -d "$body")
    else
        resp=$(wget -qO- -T 10 --header="Content-Type: application/json" --post-data="$body" "$ZAPAROO_API")
    fi
    echo "#### Zaparoo response: $resp"
    # Correcto: hay respuesta y no contiene "error". Un timeout (el script sigue
    # en marcha) también cuenta como lanzado.
    if [ -n "$resp" ] && ! echo "$resp" | grep -q '"error"'; then
        return 0
    fi
    echo "$resp" | grep -qi 'timeout' && return 0
    # Si la petición no respondió a tiempo puede que ya lo haya lanzado
    sleep 2
    update_all_running && return 0
    # Último intento: la CLI de Zaparoo
    local cli
    for cli in "$SCRIPTS_DIR/zaparoo.sh" /media/fat/zaparoo/zaparoo*.sh; do
        if [ -x "$cli" ]; then
            echo "#### Trying Zaparoo CLI: $cli -run"
            timeout 15 "$cli" -run "$text"
            sleep 2
            update_all_running && return 0
        fi
    done
    return 1
}

if [ "$FRONTEND" = zaparoo ]; then
    echo "#### Zaparoo detected"
    text="**mister.script:$UPDATE_ALL_NAME"
    [ "$fb_terminal" = "0" ] && text="$text?hidden=true"
    if zaparoo_run "$text"; then
        echo "#### update_all launched through Zaparoo"
        exit 0
    fi
    echo "#### Zaparoo could not launch the script"
    run_hidden
    exit 0
fi

# ---------------------------------------------------------- MiSTer estándar
if [ "$fb_terminal" = "0" ]; then
    run_hidden
    exit 0
fi

# Core del menú: el .rbf que tenga cargado el Main si es un menu*.rbf (con
# un juego cargado el argumento es el rbf del juego y no sirve).
core_arg=$(ps | grep -v grep | grep -oE '/MiSTer(_[A-Za-z0-9]+)? [^ ]+' | head -n1 | sed 's/^[^ ]* //')
case "$core_arg" in
    *[Mm]enu*.rbf)
        case "$core_arg" in /*) MENU_RBF="$core_arg" ;; *) MENU_RBF="/media/fat/$core_arg" ;; esac ;;
esac
echo "#### Loaded: ${core_arg:-menu} => menu core $MENU_RBF"

# Script que ejecutará agetty en tty2 (mismo formato que usa el menú Scripts)
cat > "$RUNNER" <<EOS
#!/bin/bash
export LC_ALL=en_US.UTF-8
export HOME=/root
cd $SCRIPTS_DIR
$UPDATE_ALL
echo
echo "Update All finished. Returning to menu..."
sleep 5
chvt 1
echo "load_core $MENU_RBF" > /dev/MiSTer_cmd
EOS
chmod +x "$RUNNER"

# F9 enciende la terminal (en el core del menú) y hace chvt 1. La tecla de
# mbc a veces se pierde, así que se comprueba: se pasa antes a tty2 y, si
# tras F9 la consola activa es tty1, el Main la ha procesado. Pasar antes a
# tty2 también evita apagar la terminal si ya estuviera encendida: con la
# terminal encendida en tty2 el Main ignora las teclas.
# Devuelve 0 si F9 llegó; deja la consola en tty2 lo antes posible.
press_f9() {
    local try n active mbc_pid
    for try in 1 2 3; do
        chvt 2
        echo "#### Enabling Linux terminal (F9), try $try"
        "$MBC" raw_seq {43}43 &
        mbc_pid=$!
        # mbc espera ~1 s antes y después de la tecla: vigilar tty1 mientras
        for n in $(seq 1 40); do
            sleep 0.1 2>/dev/null || sleep 1
            active=$(cat /sys/class/tty/tty0/active 2>/dev/null)
            if [ "$active" = tty1 ]; then
                chvt 2
                wait "$mbc_pid"
                return 0
            fi
        done
        wait "$mbc_pid"
    done
    return 1
}

on_menu=0
case "$core_arg" in ''|*[Mm]enu*.rbf) on_menu=1 ;; esac

load_menu() {
    echo "#### Loading menu core ($MENU_RBF)"
    echo "load_core $MENU_RBF" > /dev/MiSTer_cmd
    sleep 5
}

# Con un juego cargado hay que volver al menú (F9 solo funciona ahí). En el
# menú no se recarga, para no pasar por negro y menú.
[ "$on_menu" = 1 ] || [ "$SKIP_MENU_LOAD" = 1 ] || load_menu

# update_all ya preparado en tty2: se ve en cuanto se enciende la terminal
echo "#### Launching update_all on tty2"
setsid /sbin/agetty -a root -l "$RUNNER" --nohostname -L tty2 linux </dev/null >/dev/null 2>&1 &
sleep 1

if press_f9; then
    echo "#### F9 processed"
elif [ "$on_menu" = 1 ]; then
    # Último recurso: recargar el menú (estado conocido) y repetir
    load_menu
    if press_f9; then echo "#### F9 processed after menu reload"; else echo "#### F9 not processed"; fi
else
    echo "#### F9 not processed"
fi
chvt 2

exit 0
