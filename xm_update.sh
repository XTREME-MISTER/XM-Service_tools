#!/bin/bash
# Actualiza XM-Service_tools en /media/fat/xmsl desde la última release de GitHub
# y reinicia el servicio xmsl. Lo lanza la app (Linux Settings > Update).

repo_owner="XTREME-MISTER"
repo_name="XM-Service_tools"
script_dir="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
xmsl_bin="$script_dir/xmsl"
xmsl_port="/dev/ttyACM0"

# El curl del MiSTer no trae ruta de certificados por defecto: usar el
# cacert.pem que instala el MiSTer (el mismo que usa Update All)
ca_file="/etc/ssl/certs/cacert.pem"
if [ -f "$ca_file" ]; then
    export CURL_CA_BUNDLE="$ca_file" SSL_CERT_FILE="$ca_file"
fi

# Descarga una URL a stdout o a un fichero ($2), con curl o wget
fetch() {
    if command -v curl >/dev/null 2>&1; then
        if [ -n "$2" ]; then curl -fsSL -o "$2" "$1"; else curl -fsSL "$1"; fi
    else
        if [ -n "$2" ]; then wget -qO "$2" "$1"; else wget -qO- "$1"; fi
    fi
}

stop_xmsl() {
    # pidof busca el nombre exacto del ejecutable: no coincide con este script
    local pids
    pids=$(pidof xmsl)
    if [ -n "$pids" ]; then
        kill $pids
        echo "Terminated xmsl process(es): $pids"
        sleep 1
    fi
}

start_xmsl() {
    if [ -z "$(pidof xmsl)" ]; then
        "$xmsl_bin" "$xmsl_port" >/dev/null 2>&1 &
        echo "xmsl started"
    fi
}

# Devuelve el tag de la última release (sin depender de jq)
get_latest_tag() {
    fetch "https://api.github.com/repos/$repo_owner/$repo_name/releases/latest" \
        | grep -m1 '"tag_name"' \
        | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
}

# Descarga y descomprime la release en un temporal y, solo si todo va bien, la copia
install_release() {
    local tag=$1
    local zip_url="https://github.com/$repo_owner/$repo_name/releases/download/$tag/$tag.zip"
    local temp_dir
    temp_dir=$(mktemp -d) || return 1

    echo "Downloading release $tag..."
    if ! fetch "$zip_url" "$temp_dir/release.zip"; then
        echo "Error: download failed"
        rm -rf "$temp_dir"
        return 1
    fi

    mkdir "$temp_dir/files"
    if ! unzip -qo "$temp_dir/release.zip" -d "$temp_dir/files"; then
        echo "Error: unzip failed"
        rm -rf "$temp_dir"
        return 1
    fi

    # Si el zip trae una única carpeta raíz, usar su contenido
    local src="$temp_dir/files"
    local entries
    entries=$(ls -A "$src")
    if [ "$(echo "$entries" | wc -l)" -eq 1 ] && [ -d "$src/$entries" ]; then
        src="$src/$entries"
    fi

    # Copia todo, incluidos ficheros ocultos y subcarpetas. Cada fichero se
    # escribe aparte y se renombra encima del antiguo: así es un inodo nuevo y
    # lo que esté en marcha (este mismo script, xmsl) sigue leyendo su copia
    # vieja en vez de un fichero a medio escribir.
    if ! (
        cd "$src" || exit 1
        find . -type d | while read -r d; do
            mkdir -p "$script_dir/$d" || exit 1
        done || exit 1
        find . -type f | while read -r f; do
            cp -f "$f" "$script_dir/$f.new" && mv -f "$script_dir/$f.new" "$script_dir/$f" || exit 1
        done
    ); then
        echo "Error: copy failed"
        rm -rf "$temp_dir"
        return 1
    fi
    rm -rf "$temp_dir"

    # Quitar CR de los scripts (por si vienen con finales de línea de Windows)
    # y dar permisos de ejecución
    for f in "$script_dir"/*.sh; do
        [ -f "$f" ] && sed -i 's/\r$//' "$f"
    done
    chmod +x "$script_dir"/*.sh 2>/dev/null
    for f in xmsl mbc; do
        [ -f "$script_dir/$f" ] && chmod +x "$script_dir/$f"
    done
    # MiSTerScriptLauncher ya no se usa (launch_update_all.sh no lo necesita)
    rm -f "$script_dir/MiSTerScriptLauncher"
    return 0
}

# Todo el cuerpo va entre llaves: bash lo lee completo antes de ejecutarlo,
# así que aunque la actualización sustituya este fichero no lee líneas nuevas.
{
latest_tag=$(get_latest_tag)

if [ -z "$latest_tag" ]; then
    echo "Error: Unable to fetch release information."
else
    echo "Last release: $latest_tag"
    current_tag=""
    [ -f "$script_dir/.last_release" ] && current_tag=$(cat "$script_dir/.last_release")

    if [ "$current_tag" != "$latest_tag" ]; then
        # Parar xmsl antes de sobrescribir su binario
        stop_xmsl
        if install_release "$latest_tag"; then
            echo "$latest_tag" > "$script_dir/.last_release"
            echo "New release $latest_tag downloaded and extracted."
        else
            echo "Update failed, keeping current version."
        fi
    else
        echo "No new release available."
    fi
fi

# Asegurar que xmsl queda corriendo (una sola instancia)
start_xmsl

echo "End update"
exit 0
}
