#!/bin/bash
# =============================================================================
#  Z2C run - Exportacion / restauracion MASIVA de buzones con:
#    - N trabajadores simultaneos (xargs -P)
#    - barra de progreso estilo curl -# por buzon y global, en vivo
#    - reanudable tras interrupciones (marcadores de z2c_task.sh)
#    - cola ordenada de mayor a menor tamano de buzon (quota del origen)
#    - resumen final: cuantos buzones se procesaron, OK, con error, etc.
#      y detalle del espacio por cuenta
#
#  v2.4.0 - Optimizacion: (1) se comprueba al inicio que curl y parallel
#           esten instalados (si falta alguno se pide instalarlo y se sale);
#           (2) la cola se ordena de MAYOR a MENOR uso de quota
#           (export/*/quotas_*.txt, 3a columna de zmprov getQuotaUsage):
#           con xargs -P el orden de mailboxes.txt hacia que el buzon mas
#           grande arrancara al final y todos los trabajadores acabaran
#           ociosos esperandolo; (3) al final se detalla el espacio por
#           cuenta (en export: tgz en el directorio de volcados; en import:
#           bytes restaurados en esta corrida). z2c_task.sh v2.4.0 comprueba
#           el fin de cada descarga cada 0.2 s (antes 2 s).
#  v2.3.5 - Al EXPORTAR ya no se pregunta "donde estan los dumps": se usa
#           -p DIR > EXPORT_PATH de export/z2c.conf > defecto
#           $Z2C/export/buzones (/opt/Z2C/export/buzones en la instalación
#           estándar), ruta que SE CREA automáticamente si no existe y queda
#           guardada en el conf actualizando SOLO la línea EXPORT_PATH (se
#           conservan Z2C_ADMIN_USER/Z2C_ADMIN_PASS y los comentarios). La
#           pregunta solo queda al IMPORTAR si no existe ningún directorio
#           útil (restauraciones desde rutas externas: USB, NFS, ...).
#
#  Uso:
#     z2c_run.sh <accion> [opciones]
#
#  Acciones:
#     export         vuelca TODOS los buzones (reanudable)
#     import         restaura TODOS los buzones (reanudable)
#     export-trash   vuelca la papelera (Trash) de todos los buzones
#     import-trash   restaura la papelera
#     summary        estado por modo (cuantos completados / pendientes)
#     mark           marca buzones como completados sin procesarlos
#     unmark         quita marcadores para forzar reproceso
#
#  Opciones:
#     -j N     trabajadores simultaneos (defecto 4; recomendado 3-5)
#     -p DIR   directorio de los dumps (defecto: export/z2c.conf o export/buzones)
#     -f FILE  lista de buzones (defecto: export/mailboxes.txt)
#     -y       no pedir confirmacion
#
#  Ejemplos:
#     z2c_run.sh export -j4
#     z2c_run.sh import -j5 -y
#     z2c_run.sh summary
#     z2c_run.sh mark import-full user1@dom.com user2@dom.com
#     Z2C_FORCE=1 z2c_run.sh import -j4     # reprocesa todo
# =============================================================================

Z2C="$(cd "$(dirname "$0")" && pwd)"
TASK="$Z2C/z2c_task.sh"

msg_error() { printf '\033[1;31m%s\033[0m\n' "$*" ; }

usage() {
        cat <<'EOF'
Uso:
   z2c_run.sh <accion> [opciones]

Acciones:
   export         vuelca TODOS los buzones (reanudable)
   import         restaura TODOS los buzones (reanudable)
   export-trash   vuelca la papelera (Trash) de todos los buzones
   import-trash   restaura la papelera
   summary        estado por modo (completados / pendientes / errores)
   mark           marca buzones como completados sin procesarlos
   unmark         quita marcadores para forzar su reproceso

Opciones:
   -j N     trabajadores simultaneos (defecto 4; recomendado 3-5)
   -p DIR   directorio de los dumps (defecto: export/z2c.conf o export/buzones)
   -f FILE  lista de buzones (defecto: export/mailboxes.txt)
   -y       no pedir confirmacion
   -h       esta ayuda

Ejemplos:
   z2c_run.sh export -j4
   z2c_run.sh import -j5 -y
   z2c_run.sh summary import
   z2c_run.sh mark import-full user1@dom.com user2@dom.com
   Z2C_FORCE=1 z2c_run.sh import -j4
EOF
}

human_bytes() {
        awk -v b="${1:-0}" 'BEGIN{
                split("B KiB MiB GiB TiB",u," ")
                i=1
                while (b>=1024 && i<5) { b/=1024 ; i++ }
                if (i==1) printf "%d %s", b, u[i] ; else printf "%.1f %s", b, u[i]
        }'
}
human_secs() {
        local s=${1:-0}
        if [ "$s" -lt 60 ] ; then echo "${s}s"
        elif [ "$s" -lt 3600 ] ; then echo "$((s/60))m $((s%60))s"
        else echo "$((s/3600))h $(( (s%3600)/60 ))m"
        fi
}
safe_name() { local m="$1" ; echo "${m//\//_}" ; }

mode_for() {
        case "$1" in
                export)        echo "export-full" ;;
                import)        echo "import-full" ;;
                export-trash)  echo "export-trash" ;;
                import-trash)  echo "import-trash" ;;
        esac
}

# --- accion ------------------------------------------------------------------
ACTION="${1:-}"
case "$ACTION" in
        export|import|export-trash|import-trash|summary|mark|unmark) ;;
        *) usage ; exit 2 ;;
esac
shift

# --- opciones ----------------------------------------------------------------
J=4 ; OPT_P="" ; OPT_F="" ; ASSUME_YES=0
SUMMARY_WHAT="all"
if [ "$ACTION" = "summary" ] ; then
        case "${1:-all}" in
                export|import|export-trash|import-trash|all) SUMMARY_WHAT="${1:-all}" ; shift ;;
                *) msg_error "ERROR: 'summary' acepta: export|import|export-trash|import-trash|all" ; exit 2 ;;
        esac
fi
while getopts ":j:p:f:yh" opt ; do
        case "$opt" in
                j) J="$OPTARG" ;;
                p) OPT_P="$OPTARG" ;;
                f) OPT_F="$OPTARG" ;;
                y) ASSUME_YES=1 ;;
                h) usage ; exit 0 ;;
                *) usage ; exit 2 ;;
        esac
done
case "$J" in ''|*[!0-9]*) msg_error "ERROR: -j debe ser numerico" ; exit 2 ;; esac
[ "$J" -lt 1 ] && J=1
[ "$J" -gt 32 ] && J=32

# --- usuario (en servidores reales) -------------------------------------------
if [ -d /opt/zextras ] && [ "$(whoami)" != "zextras" ] ; then
        msg_error "ERROR: z2c_run.sh debe ejecutarse como usuario zextras" ; exit 1
fi
if [ -d /opt/zimbra ] && [ "$(whoami)" != "zimbra" ] ; then
        msg_error "ERROR: z2c_run.sh debe ejecutarse como usuario zimbra" ; exit 1
fi

# --- dependencias: curl y parallel son requisito del kit Z2C -------------------
# curl: descarga/subida de buzones grandes en streaming (zmmailbox muere de
# OutOfMemoryError). parallel: alternativa documentada para lanzar los
# scripts export/script_*.sh. Si falta alguno, se pide instalarlo y se sale.
missing_deps=""
for dep in curl parallel ; do
        command -v "$dep" >/dev/null 2>&1 || missing_deps="$missing_deps $dep"
done
if [ -n "$missing_deps" ] ; then
        msg_error "ERROR: faltan programas requeridos:$missing_deps"
        echo ""
        echo "  Instálalos (como root) y vuelve a ejecutar. Por ejemplo:"
        echo "    Debian/Ubuntu:  apt-get install$missing_deps"
        echo "    RHEL/CentOS:    yum install$missing_deps    (parallel viene del repositorio EPEL)"
        echo "    openSUSE:       zypper install$missing_deps"
        exit 1
fi

[ -f "$TASK" ] || { msg_error "ERROR: no existe $TASK" ; exit 2 ; }
chmod +x "$TASK" 2>/dev/null

# --- configuracion y lista de buzones ------------------------------------------
[ -f "$Z2C/export/z2c.conf" ] && . "$Z2C/export/z2c.conf"

load_list() { # $1=archivo -> array ALL_MBOX
        ALL_MBOX=()
        local m
        if [ -n "$1" ] && [ -f "$1" ] ; then
                while IFS= read -r m ; do
                        m="${m%$'\r'}"
                        m="${m#"${m%%[![:space:]]*}"}"
                        m="${m%"${m##*[![:space:]]}"}"
                        [ -n "$m" ] && ALL_MBOX+=("$m")
                done < "$1"
        fi
}

count_done() { # $1=dir_done -> cuantos de la lista tienen .ok
        local m n=0
        for m in "${ALL_MBOX[@]}" ; do
                [ -f "$1/$(safe_name "$m").ok" ] && n=$((n+1))
        done
        echo $n
}
count_failed() { # $1=dir_failed $2=dir_done
        local m n=0
        for m in "${ALL_MBOX[@]}" ; do
                [ -f "$1/$(safe_name "$m").err" ] && [ ! -f "$2/$(safe_name "$m").ok" ] && n=$((n+1))
        done
        echo $n
}

state_base_for() { # $1=modo
        case "$1" in
                export-*) echo "$Z2C/export" ;;
                import-*) echo "$Z2C/import_state" ;;
        esac
}

# --- detalle final: espacio por cuenta (bytes TAB buzon, mayor primero) --------
space_by_account() {
        local m b f p
        case "$mode" in
        export-*)
                # espacio en disco de los volcados de cada cuenta (según modo)
                local -a pats=()
                case "$mode" in
                        export-full)  pats=( "{M}.tgz" "Calendar-{M}.tgz" "Contacts-{M}.tgz" "Emailed-Contacts-{M}.tgz" "Tasks-{M}.tgz" ) ;;
                        export-trash) pats=( "{M}-Trash.tgz" ) ;;
                esac
                for m in "${ALL_MBOX[@]}" ; do
                        b=0
                        for p in "${pats[@]}" ; do
                                f="$dumpdir/${p//\{M\}/$m}"
                                [ -f "$f" ] && b=$(( b + $(stat -c %s "$f" 2>/dev/null || echo 0) ))
                        done
                        [ "$b" -gt 0 ] && printf '%s\t%s\n' "$b" "$m"
                done | sort -t$'\t' -k1,1nr
                ;;
        import-*)
                # bytes restaurados en esta corrida (results.tsv: st TAB mb TAB secs TAB bytes)
                awk -F'\t' '($1=="OK"||$1=="FAIL") && ($4+0)>0 {print $4"\t"$2}' "$RES" 2>/dev/null \
                        | sort -t$'\t' -k1,1nr
                ;;
        esac
}

# ==============================================================================
#  ACCIONES SIMPLES: mark / unmark
# ==============================================================================
if [ "$ACTION" = "mark" ] || [ "$ACTION" = "unmark" ] ; then
        [ $# -ge 1 ] || { msg_error "ERROR: indica el modo y al menos un buzon" ; usage ; exit 2 ; }
        md="$(mode_for "$1")" ; [ -z "$md" ] && md="$1"
        case "$md" in
                export-full|import-full|export-trash|import-trash) ;;
                *) msg_error "ERROR: modo desconocido: $1" ; exit 2 ;;
        esac
        shift
        [ $# -ge 1 ] || { msg_error "ERROR: indica al menos un buzon" ; exit 2 ; }
        SB="$(state_base_for "$md")"
        mkdir -p "$SB/done/$md" "$SB/progress/$md" "$SB/failed/$md"
        n=0
        for m in "$@" ; do
                safe="$(safe_name "$m")"
                if [ "$ACTION" = "mark" ] ; then
                        printf 'buzon: %s\nmodo:  %s\nfecha: %s\nnota:  marcado manualmente\n' "$m" "$md" "$(date)" > "$SB/done/$md/$safe.ok"
                else
                        rm -f "$SB/done/$md/$safe.ok" "$SB/progress/$md/$safe.steps" "$SB/failed/$md/$safe.err"
                fi
                n=$((n+1))
        done
        if [ "$ACTION" = "mark" ] ; then
                echo "$n buzon(es) marcados como completados en '$md'"
        else
                echo "$n buzon(es) desmarcados en '$md' (se reprocesaran)"
        fi
        exit 0
fi

# ==============================================================================
#  ACCION: summary
# ==============================================================================
if [ "$ACTION" = "summary" ] ; then
        listfile="${OPT_F:-$Z2C/export/mailboxes.txt}"
        load_list "$listfile"
        total=${#ALL_MBOX[@]}
        echo ""
        echo "=============================================================="
        echo " Z2C - estado de los buzones"
        echo "=============================================================="
        if [ "$total" -eq 0 ] ; then
                echo " (no hay lista de buzones: $listfile)"
        fi
        printf " %-15s %10s %11s %8s %9s\n" "Modo" "Buzones" "Completados" "Errores" "Pendientes"
        if [ "$SUMMARY_WHAT" = "all" ] ; then
                modes="export-full import-full export-trash import-trash"
        else
                modes="$(mode_for "$SUMMARY_WHAT")"
        fi
        for md in $modes ; do
                SB="$(state_base_for "$md")"
                dd="$SB/done/$md" ; fd="$SB/failed/$md"
                if [ ! -d "$dd" ] && [ ! -d "$fd" ] ; then
                        printf " %-15s %10s %11s %8s %9s\n" "$md" "$total" "-" "-" "$total"
                        continue
                fi
                n_done=$(count_done "$dd")
                n_fail=$(count_failed "$fd" "$dd")
                n_left=$(( total - n_done ))
                printf " %-15s %10d %11d %8d %9d\n" "$md" "$total" "$n_done" "$n_fail" "$n_left"
        done
        echo "=============================================================="
        exit 0
fi

# ==============================================================================
#  ACCIONES DE PROCESO: export / import / export-trash / import-trash
# ==============================================================================
mode="$(mode_for "$ACTION")"

# --- directorio de los volcados ------------------------------------------------
# Prioridad: -p DIR > EXPORT_PATH de export/z2c.conf > defecto
# $Z2C/export/buzones (/opt/Z2C/export/buzones en la instalación estándar).
# Al EXPORTAR la ruta SE CREA automáticamente si no existe y queda guardada
# en export/z2c.conf actualizando SOLO la línea EXPORT_PATH (se conservan
# Z2C_ADMIN_USER/Z2C_ADMIN_PASS y los comentarios). Al IMPORTAR los
# volcados deben existir: se usan el conf o el defecto solo si existen, y la
# pregunta queda como último recurso para restaurar desde rutas externas.
default_dumpdir="$Z2C/export/buzones"
dumpdir="${OPT_P:-${EXPORT_PATH:-}}"

save_export_path() { # $1=ruta -> guarda EXPORT_PATH en export/z2c.conf
        # conservando el resto del archivo (credenciales admin, comentarios)
        local f="$Z2C/export/z2c.conf" tmp="$Z2C/export/z2c.conf.new.$$" q
        mkdir -p "$Z2C/export"
        q="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
        if [ -f "$f" ] ; then
                grep -v '^EXPORT_PATH=' "$f" > "$tmp"
        else
                printf '# z2c.conf - generado por z2c_run.sh %s\n' "$(date '+%d/%m/%Y %H:%M')" > "$tmp"
        fi
        { echo "EXPORT_PATH='$q'" ; cat "$tmp" ; } > "$f"
        rm -f "$tmp"
        chmod 600 "$f" 2>/dev/null
}

case "$ACTION" in
        export*)
                # exportar: sin -p ni conf se usa el defecto, que se crea
                # (mkdir -p) si no existía, y se deja guardado en el conf
                [ -z "$dumpdir" ] && dumpdir="$default_dumpdir"
                mkdir -p "$dumpdir" 2>/dev/null || { msg_error "ERROR: no se pudo crear $dumpdir" ; exit 2 ; }
                [ "${EXPORT_PATH:-}" != "$dumpdir" ] && save_export_path "$dumpdir"
                ;;
        import*)
                # si la ruta absoluta del conf corresponde al servidor origen
                # y aquí no existe, pero los dumps vinieron dentro de la
                # carpeta Z2C, usar la carpeta local
                if [ -z "$OPT_P" ] && [ ! -d "$dumpdir" ] && [ -d "$default_dumpdir" ] ; then
                        dumpdir="$default_dumpdir"
                fi
                if [ -z "$dumpdir" ] ; then
                        read -p "Donde esta el directorio de los dumps? " dumpdir
                        [ -n "$dumpdir" ] && save_export_path "$dumpdir"
                fi
                [ -d "$dumpdir" ] || { msg_error "ERROR: el directorio de los volcados no existe (${dumpdir:-sin definir})." ; echo "       Usa -p DIR, o copia los volcados a $default_dumpdir" ; exit 2 ; }
                ;;
esac

listfile="${OPT_F:-$Z2C/export/mailboxes.txt}"
load_list "$listfile"
total=${#ALL_MBOX[@]}
[ "$total" -gt 0 ] || { msg_error "ERROR: la lista de buzones esta vacia ($listfile). Ejecuta z2c.sh primero o usa -f." ; exit 2 ; }

SB="$(state_base_for "$mode")"
DONE_D="$SB/done/$mode" ; PROG_D="$SB/progress/$mode" ; FAIL_D="$SB/failed/$mode"
LOG_D="$Z2C/log/$mode"
mkdir -p "$DONE_D" "$PROG_D" "$FAIL_D" "$LOG_D"

# --- clasificar pendientes vs completados --------------------------------------
done_before=0
pending=()
for m in "${ALL_MBOX[@]}" ; do
        if [ -f "$DONE_D/$(safe_name "$m").ok" ] && [ "${Z2C_FORCE:-0}" != "1" ] ; then
                done_before=$((done_before+1))
        else
                pending+=("$m")
        fi
done
n_pending=${#pending[@]}

# --- ordenar la cola de mayor a menor tamano de buzon --------------------------
# xargs -P despacha en el orden de la lista: si el buzon mas grande arranca
# ultimo, el proceso entero acaba esperandolo con los demas trabajadores
# ociosos. z2c.sh ya exporta el uso de cada cuenta (zmprov getQuotaUsage ->
# export/DOM/quotas_DOM.txt, formato "cuenta limite usado": el USO es la 3a
# columna), asi que los pendientes se ordenan de mayor a menor uso; si no hay
# datos de quota se conserva el orden de la lista.
queue_sorted=0 ; n_with_quota=0
if [ "$n_pending" -gt 1 ] ; then
        qtmp=$(mktemp "${TMPDIR:-/tmp}/z2c-sizes.XXXXXX")
        for qf in "$Z2C"/export/*/quotas_*.txt ; do
                [ -f "$qf" ] && awk '{print $3"\t"$1}' "$qf" >> "$qtmp" 2>/dev/null
        done
        if [ -s "$qtmp" ] ; then
                # ojo: sin pipe en el for (una pipe crea una subshell y el
                # contador n_with_quota se perderia)
                : > "$qtmp.raw"
                for m in "${pending[@]}" ; do
                        sz=$(awk -F'\t' -v mb="$m" '$2==mb{printf "%.0f", $1; exit}' "$qtmp")
                        [ -n "${sz:-}" ] && n_with_quota=$((n_with_quota+1))
                        printf '%020d\t%s\n' "${sz:-0}" "$m" >> "$qtmp.raw"
                done
                sort -t$'\t' -k1,1nr "$qtmp.raw" | cut -f2- > "$qtmp.ord"
                pending=()
                while IFS= read -r m ; do
                        [ -n "$m" ] && pending+=("$m")
                done < "$qtmp.ord"
                queue_sorted=1
        fi
        rm -f "$qtmp" "$qtmp.ord" "$qtmp.raw" 2>/dev/null
fi

verbo="Exportacion"
case "$mode" in import-*) verbo="Restauracion" ;; esac

echo ""
echo "================================================================"
echo " Z2C - $verbo de buzones ($mode)"
echo "================================================================"
printf "  Buzones en la lista:        %d\n" "$total"
printf "  Completados antes:          %d  (se omiten)\n" "$done_before"
printf "  Pendientes por procesar:    %d\n" "$n_pending"
printf "  Trabajadores simultaneos:   %d\n" "$J"
if [ "$queue_sorted" -eq 1 ] ; then
        printf "  Cola ordenada por tamano:    si - mayor primero (%d de %d pendientes con datos de quota)\n" "$n_with_quota" "$n_pending"
else
        printf "  Cola ordenada por tamano:    no (sin quotas_*.txt: orden de la lista)\n"
fi
printf "  Directorio de dumps:        %s\n" "$dumpdir"
printf "  Registro:                   %s\n" "$LOG_D"
echo  "  Cancelar sin perder avance: Ctrl-C  (reanudar: mismo comando)"
case "$mode" in import-*)
        echo "  Recuerda: socket_so_timeout alto (ver INSTALL.txt)"
        ;;
esac
echo "================================================================"

if [ "$n_pending" -eq 0 ] ; then
        echo " Nada que procesar: todo estaba completado anteriormente."
        echo " (para forzar reproceso: Z2C_FORCE=1 $0 $ACTION)"
        echo ""
        exit 0
fi

case "$mode" in import-*)
        if [ "$ASSUME_YES" -ne 1 ] ; then
                read -p " Deseas continuar con la restauracion de $n_pending buzones? (y/N) " resp
                case "$resp" in
                        y|Y|yes|YES|si|SI|s|S) ;;
                        *) echo " Saliendo..." ; exit 0 ;;
                esac
        fi
        ;;
esac

# --- preparacion de la corrida --------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/z2c-run.XXXXXX")"
export Z2C_STATUS_DIR="$WORK"
RES="$WORK/results.tsv"
: > "$RES"
trap 'rm -rf "$WORK" 2>/dev/null' EXIT

# --- alto del marco de progreso: que quepa en la terminal --------------------
# El marco ocupa show_max+3 filas (cabecera + barra global + una linea por
# buzon en curso + pie). El cursor queda siempre en la fila del pie (sin
# salto de linea), asi que cada refreso reescribe el marco EN SITIO.
TERM_ROWS=$(tput lines 2>/dev/null || echo 24)
case "$TERM_ROWS" in ''|*[!0-9]*) TERM_ROWS=24 ;; esac
[ "$TERM_ROWS" -lt 6 ] && TERM_ROWS=6
show_max=$J
if [ $(( TERM_ROWS - 5 )) -lt "$show_max" ] ; then show_max=$(( TERM_ROWS - 5 )) ; fi
[ "$show_max" -lt 1 ] && show_max=1
frame_h=$(( show_max + 3 ))
interrupted=0
T0=$(date +%s)

on_signal() {
        interrupted=1
        kill "$MON" 2>/dev/null
        kill "$XPID" 2>/dev/null
        pkill -TERM -P "$XPID" 2>/dev/null
        pkill -TERM -f "$TASK $mode " 2>/dev/null
        return 0
}
trap 'on_signal' INT TERM

# --- monitor de progreso (barra estilo curl -#) -----------------------------------
monitor() {
        local tty=0 ; [ -t 1 ] && tty=1
        local COLS
        COLS=$(tput cols 2>/dev/null || echo 100)
        case "$COLS" in ''|*[!0-9]*) COLS=100 ;; esac
        [ "$COLS" -lt 40 ] && COLS=40
        # PID real de este subshell y del runner (nota: $$/$PPID en un subshell
        # reportan los del shell principal, no valen aqui)
        local mypid parent
        mypid="${BASHPID:-$$}"
        parent=$(awk '/^PPid:/{print $2}' "/proc/$mypid/status" 2>/dev/null)
        [ -z "$parent" ] && parent=1
        local first=1 last_n=0 last_beat line st lmb lsc lby
        local now n_ok n_fail n_skip n_res processed pct fill rest bar i
        local n_shown mb cur tot lbl t0s el
        last_beat=$(date +%s)
        [ "$tty" -eq 1 ] && printf '\033[?25l'
        while : ; do
                # si el runner muere de forma no atrapable (kill -9), detener todo y salir
                if ! kill -0 "$parent" 2>/dev/null ; then
                        pkill -TERM -f "xargs -P.*z2c_task.sh" 2>/dev/null
                        pkill -TERM -f "$TASK $mode " 2>/dev/null
                        [ "$tty" -eq 1 ] && printf '\033[?25h'
                        exit 0
                fi
                n_ok=0 ; n_fail=0 ; n_skip=0 ; n_res=0
                if [ -s "$RES" ] ; then
                        read n_ok n_fail n_skip n_res <<< "$(awk -F'\t' '{if($1=="OK")o++; else if($1=="FAIL")f++; else if($1=="SKIP")s++} END{print o+0, f+0, s+0, NR}' "$RES")"
                fi
                now=$(date +%s)
                processed=$(( done_before + n_res ))
                if [ "$tty" -eq 1 ] ; then
                        # reservar las filas del marco solo la primera vez
                        if [ "$first" -eq 1 ] ; then
                                for (( i=0 ; i<frame_h-1 ; i++ )) ; do echo "" ; done
                                first=0
                        fi
                        # subir al inicio del marco y volver a la columna 0:
                        # el marco ocupa frame_h filas y el cursor queda en la
                        # ultima (el pie no lleva salto de linea)
                        printf '\033[%dA\r' "$(( frame_h - 1 ))"
                        # encabezado
                        line=$(printf ' Z2C %s - procesados %d/%d - OK: %d  ERROR: %d  - transcurrido %s' \
                                "$mode" "$processed" "$total" "$n_ok" "$n_fail" "$(human_secs $(( now - T0 )))")
                        printf '%.*s\033[K\n' "$COLS" "$line"
                        # barra global
                        pct=$(( total > 0 ? processed*100/total : 100 ))
                        fill=$(( total > 0 ? processed*40/total : 40 ))
                        [ "$fill" -gt 40 ] && fill=40
                        rest=$(( 40 - fill ))
                        bar=""
                        for (( i=0 ; i<fill ; i++ )) ; do bar+="#" ; done
                        for (( i=0 ; i<rest  ; i++ )) ; do bar+="." ; done
                        line=$(printf ' [%s] %3d%% (%d/%d buzones)' "$bar" "$pct" "$processed" "$total")
                        printf '%.*s\033[K\n' "$COLS" "$line"
                        # una linea por buzon en curso (como maximo show_max)
                        n_shown=0
                        while IFS='|' read -r mb cur tot lbl t0s ; do
                                [ -n "$mb" ] || continue
                                [ "$n_shown" -ge "$show_max" ] && break
                                el=$(( now - t0s ))
                                pct=$(( tot > 0 ? cur*100/tot : 0 ))
                                fill=$(( tot > 0 ? cur*20/tot : 0 ))
                                [ "$fill" -gt 20 ] && fill=20
                                bar=""
                                for (( i=0 ; i<fill ; i++ )) ; do bar+="#" ; done
                                for (( i=0 ; i<20-fill ; i++ )) ; do bar+="." ; done
                                line=$(printf '  [%s] %3d%% (%d/%d) %-16.16s %-30.30s %s' "$bar" "$pct" "$cur" "$tot" "$lbl" "$mb" "$(human_secs $el)")
                                printf '%.*s\033[K\n' "$COLS" "$line"
                                n_shown=$((n_shown+1))
                        done < <(LC_ALL=C sort -t'|' -k1,1 "$Z2C_STATUS_DIR"/task-*.status 2>/dev/null)
                        while [ "$n_shown" -lt "$show_max" ] ; do
                                printf '\033[K\n'
                                n_shown=$((n_shown+1))
                        done
                        # pie: se reescribe siempre en la MISMA fila
                        line=' Ctrl-C para cancelar - puedes reanudar despues con el mismo comando'
                        printf '%.*s\033[K' "$COLS" "$line"
                else
                        # sin terminal: una linea por cada buzon terminado + latido cada 60s
                        if [ "$n_res" -gt "$last_n" ] ; then
                                i=1
                                while IFS=$'\t' read -r st lmb lsc lby ; do
                                        [ -z "$st" ] && continue
                                        printf '  [%d/%d] %s %s (%s, %s)\n' \
                                                "$(( done_before + last_n + i ))" "$total" "$st" "$lmb" \
                                                "$(human_secs ${lsc:-0})" "$(human_bytes ${lby:-0})"
                                        i=$((i+1))
                                done < <(tail -n +"$(( last_n + 1 ))" "$RES" 2>/dev/null)
                                last_n="$n_res"
                        fi
                        if [ $(( now - last_beat )) -ge 60 ] ; then
                                printf '  ... en curso - %d/%d procesados - transcurrido %s\n' "$processed" "$total" "$(human_secs $(( now - T0 )))"
                                last_beat="$now"
                        fi
                fi
                if [ "$tty" -eq 1 ] ; then sleep 0.3 ; else sleep 2 ; fi
        done
}

monitor & MON=$!

# --- cola de trabajo + trabajadores (xargs -P) -----------------------------------
printf '%s\n' "${pending[@]}" > "$WORK/queue.txt"

xargs -P "$J" -I{} bash -c '
        task="$1" ; mode="$2" ; box="$3" ; dump="$4" ; logd="$5"
        safe="${box//\//_}"
        exec >"$logd/$safe.log" 2>&1
        exec "$task" "$mode" "$box" "$dump"
' _ "$TASK" "$mode" '{}' "$dumpdir" "$LOG_D" < "$WORK/queue.txt" &
XPID=$!
wait "$XPID"
XRC=$?

kill "$MON" 2>/dev/null
wait "$MON" 2>/dev/null
[ "$interrupted" -eq 1 ] && sleep 1
if [ -t 1 ] ; then
        printf '\033[?25h'
        printf '\033[%dA\r\033[J' "$(( frame_h - 1 ))"
fi

# --- resumen final ----------------------------------------------------------------
elapsed=$(( $(date +%s) - T0 ))
n_ok=0 ; n_fail=0 ; n_skip=0 ; bytes_total=0
while IFS=$'\t' read -r st mb sc by ; do
        [ -z "$st" ] && continue
        case "$st" in
                OK)   n_ok=$((n_ok+1)) ;;
                FAIL) n_fail=$((n_fail+1)) ;;
                SKIP) n_skip=$((n_skip+1)) ;;
        esac
        bytes_total=$(( bytes_total + ${by:-0} ))
done < "$RES"
n_done_now=$(count_done "$DONE_D")
n_remaining=$(( total - n_done_now ))

sep="================================================================"
echo ""
echo "$sep"
if [ "$interrupted" -eq 1 ] ; then
        echo " PROCESO INTERRUMPIDO - el avance queda guardado."
        echo " Para reanudar desde donde se quedo, ejecuta de nuevo:"
        echo "   $0 $ACTION -j $J"
        echo "$sep"
fi
echo " RESUMEN - Z2C $mode - $(date '+%d/%m/%Y %H:%M')"
echo "$sep"
printf "  Buzones en la lista:          %d\n" "$total"
printf "  Buzones procesados en esta corrida:  %d\n" "$(( n_ok + n_fail + n_skip ))"
printf "    Completados OK:             %d\n" "$n_ok"
printf "    Con errores:                %d\n" "$n_fail"
[ "$n_skip" -gt 0 ] && printf "    Omitidos:                   %d\n" "$n_skip"
printf "  Completados antes:            %d\n" "$done_before"
printf "  Completados a la fecha:       %d de %d\n" "$n_done_now" "$total"
printf "  Pendientes restantes:         %d\n" "$n_remaining"
printf "  Datos procesados:             %s en %s" "$(human_bytes $bytes_total)" "$(human_secs $elapsed)"
if [ "$elapsed" -gt 0 ] && [ "$bytes_total" -gt 0 ] ; then
        printf " (%s/s)" "$(human_bytes $(( bytes_total / elapsed )))"
fi
printf "\n"
if [ "$n_fail" -gt 0 ] ; then
        echo "----------------------------------------------------------------"
        echo "  Buzones con errores (se reintentaran en la proxima corrida):"
        awk -F'\t' '$1=="FAIL"{print "    - " $2}' "$RES"
        echo "  Detalle del error en:"
        echo "    $FAIL_D/"
        echo "    $LOG_D/"
fi

# --- detalle: espacio por cuenta ------------------------------------------------
echo "----------------------------------------------------------------"
case "$mode" in
        export-*) echo "  Espacio por cuenta (volcados en $dumpdir):" ;;
        import-*) echo "  Espacio restaurado por cuenta (esta corrida):" ;;
esac
n_rows=0 ; sum_acct=0
while IFS=$'\t' read -r b m ; do
        [ -z "${m:-}" ] && continue
        n_rows=$((n_rows+1)) ; sum_acct=$(( sum_acct + ${b:-0} ))
        [ "$n_rows" -le 50 ] && printf "    %10s  %s\n" "$(human_bytes "${b:-0}")" "$m"
done < <(space_by_account)
[ "$n_rows" -gt 50 ] && echo "    ... y $(( n_rows - 50 )) cuentas mas"
if [ "$n_rows" -gt 0 ] ; then
        printf "    %10s  TOTAL (%d cuentas)\n" "$(human_bytes $sum_acct)" "$n_rows"
else
        echo "    (sin datos de espacio)"
fi
case "$mode" in
        export-*)
                # uso total segun la quota del origen (auditoria: comparar con
                # el TOTAL de volcados; diferencias grandes = cuentas faltantes)
                if ls "$Z2C"/export/*/quotas_*.txt >/dev/null 2>&1 ; then
                        qlist=$(mktemp "${TMPDIR:-/tmp}/z2c-qlist.XXXXXX")
                        printf '%s\n' "${ALL_MBOX[@]}" > "$qlist"
                        qsum=$(awk 'NR==FNR{want[$1]=1; next} ($1 in want){s+=$3} END{printf "%.0f", s+0}' \
                                "$qlist" "$Z2C"/export/*/quotas_*.txt 2>/dev/null)
                        rm -f "$qlist"
                        [ -n "$qsum" ] && [ "$qsum" -gt 0 ] \
                                && printf "    %10s  USO TOTAL segun quota del origen (lista completa)\n" "$(human_bytes "$qsum")"
                fi
                [ -d "$dumpdir" ] \
                        && printf "    Ocupacion en disco de %s: %s\n" "$dumpdir" "$(du -sh "$dumpdir" 2>/dev/null | cut -f1)"
                ;;
esac
echo "$sep"

if [ "$interrupted" -eq 1 ] ; then exit 130 ; fi
[ "$n_fail" -gt 0 ] && exit 1
exit 0
