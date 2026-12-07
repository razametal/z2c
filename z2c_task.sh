#!/bin/bash
# =============================================================================
#  Z2C task - Procesa UN buzón: exportación o restauración de sus .tgz
#  Parte de Z2C (Anahuac's Zimbra To Carbonio)
#  Basado en el original de Anahuac de Paula Gil <anahuac@anahuac.eu> @2023
#  Mejoras (reanudable, progreso y resumen) - GPL v3
#
#  v2.4.0 - Optimizacion de la transferencia: (1) curl pasa a ser requisito
#           (se comprueba al inicio: sin el, los buzones grandes mueren de
#           OutOfMemoryError); (2) curl_fetch comprueba el fin de la descarga
#           cada 0.2 s en vez de 2 s (cada paso diminuto dejaba de perder
#           hasta 2 s) y la barra/status solo se redibuja cada 2 s.
#           v2.4.0 en z2c_run.sh ordena la cola de mayor a menor tamaño y
#           detalla el espacio por cuenta al final.
#
#  v2.3.5 - La ruta por defecto de los volcados ($Z2C/export/buzones, o sea
#           /opt/Z2C/export/buzones en la instalación estándar) ahora SE USA
#           Y SE CREA automáticamente al EXPORTAR cuando no se pasa 3er
#           argumento y no hay export/z2c.conf (antes moría con "ERROR: se
#           desconoce el directorio de los dumps"). Al IMPORTAR no se crea
#           ningún directorio vacío: se usan el conf o el defecto solo si
#           existen, y el error explica cómo continuar.
#
#  v2.3.4 - FIX CRÍTICO de autenticación: el AuthRequest del SOAP de
#           administración usaba <account by='name'>, pero en el namespace
#           urn:zimbraAdmin el elemento correcto es <name> (<account> es del
#           namespace de usuario). Por eso el servidor rechazaba TODAS las
#           credenciales candidatas (pasos 1 y 2 del --test-auth) y nunca
#           había token admin ni token delegado. El token delegado ahora se
#           pide PRIMERO por SOAP admin (determinista, igual que el "ver
#           correo como" de la consola) y zmsoap queda como respaldo (se
#           añade la variante --json y las respuestas de error se registran
#           en el log). z2c.sh v2.3.4 pide el usuario y la clave del admin y
#           los guarda en export/z2c.conf (Z2C_ADMIN_USER/Z2C_ADMIN_PASS);
#           también se pueden añadir a mano en ese archivo.
#
#  v2.3.3 - La autenticación de las transferencias curl ahora replica
#           EXACTAMENTE lo que hace "zmmailbox -z -m": se pide primero un
#           TOKEN DELEGADO del buzón (con zmsoap -z, las mismas credenciales
#           que ya acepta el servidor en los pasos de carpetas; y si zmsoap
#           no está, con el SOAP de administración). Como respaldo: token
#           admin en cookie ZM_ADMIN_AUTH_TOKEN, token admin en cookie
#           ZM_AUTH_TOKEN y HTTP Basic. Cada intento queda registrado en el
#           log (incluido el fault SOAP si algo falla), así se diagnostica
#           a distancia. NUEVO modo de pre-flight:
#               z2c_task.sh --test-auth <buzon>
#           comprueba en menos de un minuto la autenticación antes de
#           exportar. El log de cada buzón empieza con la versión del script:
#           sirve para verificar qué versión corre realmente el servidor.
#
#  Uso:
#     z2c_task.sh <modo> <buzon> [dir_tgz]
#
#     modo        export-full  | import-full | export-trash | import-trash
#                 --test-auth  (comprueba la autenticación curl del buzón)
#     buzon       cuenta, p.ej. usuario@dominio.com
#     dir_tgz     directorio de los .tgz (por defecto: export/z2c.conf)
#
#  Reanudación tras una interrupción:
#     El avance se guarda en marcadores:
#       <estado>/done/<modo>/<buzon>.ok        buzón totalmente procesado
#       <estado>/progress/<modo>/<buzon>.steps carpetas ya procesadas
#       <estado>/failed/<modo>/<buzon>.err     último error
#     <estado> es export/ (exportaciones) o import_state/ (importaciones).
#     Al volver a ejecutar se salta lo ya completado (buzón y carpeta).
#
#  Carpetas vacías:
#     Cuando una carpeta del origen está VACÍA, el servidor responde
#     "204 No Content" (y "404 Not Found" si la carpeta no existe) y
#     zmmailbox lo reporta como error. Aquí NO es error: se marca la
#     carpeta como hecha (sin crear tgz) y se sigue. Un buzón totalmente
#     vacío se registra con "vacio: si" y en la importación se omite.
#
#  Buzones grandes (transferencia con curl):
#     zmmailbox getRestURL carga el volcado COMPLETO de un buzón en la RAM de
#     su JVM (ByteArrayOutputStream) y muere con "OutOfMemoryError: Java heap
#     space" en buzones de cientos de MiB. Por eso el volcado completo del
#     buzón (y la papelera) se baja con curl directo a disco (streaming),
#     autenticando igual que zmmailbox -z -m (token delegado del buzón;
#     ver la nota de "Autenticacion" más abajo); si una carpeta dada con
#     zmmailbox se queda sin RAM, se reintenta con curl.
#     En la importación, si zmmailbox se queda sin RAM subiendo el tgz,
#     también se reintenta con curl en streaming.
#
#  Variables de entorno:
#     Z2C_STATUS_DIR  (la asigna z2c_run.sh) estado en vivo + results.tsv
#     Z2C_FORCE=1     reprocesa aunque esté marcado como terminado
# =============================================================================

Z2C="$(cd "$(dirname "$0")" && pwd)"
Z2C_TASK_VERSION="2.4.0"
mode="${1:-}"
mailbox="${2:-}"
dumpdir="${3:-}"

# --- zmmailbox en el PATH (por si acaso) ------------------------------------
for _p in /opt/zimbra/bin /opt/zextras/bin ; do
        case ":$PATH:" in
                *":$_p:"*) ;;
                *) [ -d "$_p" ] && PATH="$PATH:$_p" ;;
        esac
done
export PATH

msg_error() { printf '\033[1;31m%s\033[0m\n' "$*" ; }

usage() {
        echo "Uso: $0 <modo> <buzon> [dir_tgz]"
        echo "   modo: export-full | import-full | export-trash | import-trash"
        echo "         --test-auth  (prueba la autenticacion curl para <buzon>)"
        echo "   version de z2c_task: $Z2C_TASK_VERSION"
        exit 2
}

[ -z "$mode" ] && usage
[ -z "$mailbox" ] && usage
case "$mode" in
        export-full|import-full|export-trash|import-trash|--test-auth) ;;
        *) usage ;;
esac

# --- usuario (en servidores reales) -----------------------------------------
if [ -d /opt/zextras ] && [ "$(whoami)" != "zextras" ] ; then
        msg_error "ERROR: z2c_task.sh debe ejecutarse como usuario zextras"
        exit 1
fi
if [ -d /opt/zimbra ] && [ "$(whoami)" != "zimbra" ] ; then
        msg_error "ERROR: z2c_task.sh debe ejecutarse como usuario zimbra"
        exit 1
fi

# --- dependencias: curl es requisito (volcados en streaming) ------------------
# Sin curl, zmmailbox carga el tgz COMPLETO en RAM y muere con
# OutOfMemoryError en los buzones grandes: mejor fallar aqui con un mensaje
# claro que a mitad de migracion.
if ! command -v curl >/dev/null 2>&1 ; then
        msg_error "ERROR: curl no esta instalado y es necesario para volcar/subir los buzones."
        echo "       Instalalo y vuelve a ejecutar. Por ejemplo:"
        echo "         Debian/Ubuntu:  sudo apt-get install curl"
        echo "         RHEL/CentOS:    sudo yum install curl"
        echo "         openSUSE:       sudo zypper install curl"
        exit 1
fi

# --- directorio de los tgz: 3er argumento > export/z2c.conf > defecto --------
# Ruta por defecto: $Z2C/export/buzones (= /opt/Z2C/export/buzones en la
# instalación estándar). Al EXPORTAR se usa y SE CREA automáticamente si
# hace falta; al IMPORTAR los .tgz deben existir previamente (no se crea un
# directorio vacío en el servidor de destino).
default_dumpdir="$Z2C/export/buzones"
if [ "$mode" != "--test-auth" ] ; then
        if [ -z "$dumpdir" ] ; then
                if [ -f "$Z2C/export/z2c.conf" ] ; then
                        . "$Z2C/export/z2c.conf"
                        dumpdir="${EXPORT_PATH:-}"
                fi
        fi
        case "$mode" in
                export-*)
                        # exportar: sin 3er argumento ni conf se usa el defecto,
                        # que se crea (mkdir -p) si no existía
                        [ -z "$dumpdir" ] && dumpdir="$default_dumpdir"
                        mkdir -p "$dumpdir" 2>/dev/null || { msg_error "ERROR: no se pudo crear $dumpdir" ; exit 2 ; }
                        ;;
                import-*)
                        # importar: si la ruta del conf es del servidor origen y
                        # aquí no existe, usar los dumps que viajaron dentro de
                        # la carpeta Z2C; sin conf, el defecto.
                        if [ ! -d "$dumpdir" ] && [ -d "$default_dumpdir" ] ; then
                                dumpdir="$default_dumpdir"
                        fi
                        [ -z "$dumpdir" ] && dumpdir="$default_dumpdir"
                        if [ ! -d "$dumpdir" ] ; then
                                msg_error "ERROR: no existe el directorio de los volcados ($dumpdir)."
                                echo "       Pásalo como 3er argumento, copia los volcados a"
                                echo "       $default_dumpdir, o genera export/z2c.conf con z2c.sh"
                                exit 2
                        fi
                        ;;
        esac
fi

# --- pasos: etiqueta | url REST | nombre de archivo ---------------------------
case "$mode" in
        --test-auth)
                steps=()
                ;;
        export-full)
                steps=(
                        'Calendar|/Calendar/?fmt=tgz|Calendar-{M}.tgz'
                        'Contacts|/Contacts/?fmt=tgz|Contacts-{M}.tgz'
                        'Emailed Contacts|/Emailed Contacts/?fmt=tgz|Emailed-Contacts-{M}.tgz'
                        'Tasks|/Tasks/?fmt=tgz|Tasks-{M}.tgz'
                        'Buzon completo|//?fmt=tgz|{M}.tgz'
                )
                ;;
        import-full)
                # Una sola pasada: el tgz completo con resolve=skip (igual que el
                # Z2C original). La reanudación por buzón la dan los marcadores
                # .ok; si se corta a mitad de un buzón, resolve=skip evita
                # duplicar lo que ya se había importado de ese buzón.
                steps=( 'Buzon completo|//?fmt=tgz&resolve=skip|{M}.tgz' )
                ;;
        export-trash)
                steps=( 'Trash|//Trash?fmt=tgz|{M}-Trash.tgz' )
                ;;
        import-trash)
                steps=( 'Trash|//?fmt=tgz&resolve=skip|{M}-Trash.tgz' )
                ;;
esac
total=${#steps[@]}

# --- directorios de estado ----------------------------------------------------
if [ "$mode" = "--test-auth" ] ; then
        safe="${mailbox//\//_}"
        mkdir -p "$Z2C/log" 2>/dev/null
        task_log="$Z2C/log/test-auth.log"
        : > "$task_log" 2>/dev/null
else
        case "$mode" in
                export-*) state_base="$Z2C/export" ;;
                import-*) state_base="$Z2C/import_state" ;;
        esac
        done_dir="$state_base/done/$mode"
        prog_dir="$state_base/progress/$mode"
        fail_dir="$state_base/failed/$mode"
        log_dir="$Z2C/log/$mode"
        mkdir -p "$done_dir" "$prog_dir" "$fail_dir" "$log_dir"

        safe="${mailbox//\//_}"
        done_f="$done_dir/$safe.ok"
        prog_f="$prog_dir/$safe.steps"
        fail_f="$fail_dir/$safe.err"
        task_log="$log_dir/$safe.log"
fi

t0=$(date +%s)

# --- estado en vivo (para z2c_run.sh) ----------------------------------------
status_f=""
if [ -n "${Z2C_STATUS_DIR:-}" ] ; then
        status_f="$Z2C_STATUS_DIR/task-$$.status"
        : > "$status_f" 2>/dev/null
fi
trap '[ -n "${status_f:-}" ] && rm -f "$status_f" 2>/dev/null ; [ -n "${netrc_f:-}" ] && rm -f "$netrc_f" 2>/dev/null' EXIT
trap '[ -n "${CURL_PID:-}" ] && kill "$CURL_PID" 2>/dev/null ; exit 143' TERM INT

status_write() { # $1=actuales $2=total $3=etiqueta
        [ -n "$status_f" ] && printf '%s|%s|%s|%s|%s\n' "$mailbox" "$1" "$2" "$3" "$t0" > "$status_f" 2>/dev/null
}
result_write() { # $1=estado $2=segundos $3=bytes
        [ -n "${Z2C_STATUS_DIR:-}" ] && printf '%s\t%s\t%s\t%s\n' "$1" "$mailbox" "$2" "$3" >> "$Z2C_STATUS_DIR/results.tsv" 2>/dev/null
}

# --- funciones auxiliares ------------------------------------------------------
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
gzip_ok() { # $1=archivo - existe, no vacio, magia gzip (1f 8b) e integridad (gzip -t)
        local f="$1" magic
        [ -s "$f" ] || return 1
        magic=$(head -c 2 "$f" | od -An -tx1 2>/dev/null | tr -d ' \n')
        [ "$magic" = "1f8b" ] || return 1
        gzip -t "$f" 2>/dev/null
}
# ¿El origen respondió 204 (carpeta vacía) o 404 (carpeta inexistente)
# para el comando que acaba de fallar?  $1 = tamaño del log ANTES de
# ejecutar el comando, $2 = plantilla del tgz del paso. El 404 solo se
# tolera en las carpetas auxiliares, no en el tgz completo del buzón.
step_gone_empty() {
        local off="${1:-0}" tplt="$2" chunk=""
        [ -f "$task_log" ] && chunk="$(tail -c +$(( off + 1 )) "$task_log" 2>/dev/null)"
        [ -n "$chunk" ] || return 1
        if printf '%s\n' "$chunk" | grep -qi -e 'status=204' -e 'no content' ; then
                return 0
        fi
        if [ "$tplt" != '{M}.tgz' ] && [ "$tplt" != '{M}-Trash.tgz' ] ; then
                if printf '%s\n' "$chunk" | grep -qi -e 'status=404' -e 'not found' ; then
                        return 0
                fi
        fi
        return 1
}
# ¿El servidor origen registró este buzón como VACÍO al exportarlo?
# (el marcador export/done/... viaja con la carpeta Z2C al servidor nuevo)
origin_says_empty() {
        local emode okf
        case "$mode" in
                import-full)  emode="export-full" ;;
                import-trash) emode="export-trash" ;;
                *) return 1 ;;
        esac
        okf="$Z2C/export/done/$emode/$safe.ok"
        [ -f "$okf" ] && grep -q '^vacio: si' "$okf" 2>/dev/null
}
draw_progress() { # $1=actuales $2=total $3=texto  (barra estilo curl -#)
        local w=24 cur="$1" tot="$2" pct fill rest bar i
        pct=$(( tot > 0 ? cur*100/tot : 100 ))
        fill=$(( tot > 0 ? cur*w/tot : w ))
        [ "$fill" -gt "$w" ] && fill=$w
        rest=$(( w - fill ))
        bar=""
        for (( i=0 ; i<fill ; i++ )) ; do bar+="#" ; done
        for (( i=0 ; i<rest  ; i++ )) ; do bar+="." ; done
        if [ -t 1 ] ; then
                printf '\r  %s [%s] %3d%% (%d/%d) %s' "$mailbox" "$bar" "$pct" "$cur" "$tot" "$3"
        else
                printf '  %s [%s] %3d%% (%d/%d) %s\n' "$mailbox" "$bar" "$pct" "$cur" "$tot" "$3"
        fi
}

# --- transferencia REST con curl (streaming, sin limite de RAM) ----------------
# zmmailbox (getRestURL) carga el volcado COMPLETO en la RAM de su JVM
# (ByteArrayOutputStream en ZMailbox.getResource) y muere con
# "OutOfMemoryError: Java heap space" cuando el buzon pesa cientos de MiB.
# curl escribe directo a disco.
#
# Autenticación (v2.3.3/v2.3.4): se prueban varios métodos hasta que uno
# funcione. Desde v2.3.4 el AuthRequest admin usa <name> (NO <account>: ese
# era el motivo por el que el servidor rechazaba todas las credenciales).
# El PRIMERO replica lo que hace "zmmailbox -z -m" (token delegado del buzón
# + cookie ZM_AUTH_TOKEN):
#   1. token-delegado   token delegado del buzón, pedido por SOAP admin
#                       (DelegateAuthRequest con el token admin; v2.3.4) y,
#                       como respaldo, con zmsoap -z (las mismas credenciales
#                       que zmmailbox -z / zmprov)
#   2. cookie-admin     token admin en la cookie ZM_ADMIN_AUTH_TOKEN
#   3. cookie-usuario   token admin en la cookie ZM_AUTH_TOKEN
#   4. basic            HTTP Basic con credenciales admin (.netrc temporal)
# El token admin (para 2/3/4) se valida EN VIVO contra el SOAP admin
# (https://HOST:7071/service/admin/soap/) probando, en orden: Z2C_ADMIN_USER/
# Z2C_ADMIN_PASS de export/z2c.conf o del entorno; "zimbra_zmprov_adminname"
# + "zimbra_zmprov_password" (las que usan los CLI -z); "zimbra" +
# zimbra_ldap_password; "zimbra" + ldap_root_password. Cada intento y cada
# rechazo (con el fault SOAP) queda anotado en el log del buzón.
Z2C_HOST=""
Z2C_ADMIN_USER=""   # usuario admin validado en vivo
Z2C_ADMIN_PASS=""   # su clave (nunca se imprime ni se registra)
Z2C_ADMIN_TOKEN=""  # token admin de SOAP (cacheado)
Z2C_DELEG_TOKEN=""  # token delegado del buzon (cacheado)
Z2C_DELEG_VIA=""    # como se obtuvo ("zmsoap" | "soap")
Z2C_HAVE_AUTH=0     # curl tiene al menos un metodo de autenticacion
netrc_f=""          # .netrc temporal con las credenciales
if command -v zmlocalconfig >/dev/null 2>&1 ; then
        Z2C_HOST="$(zmlocalconfig -m nokey zimbra_server_hostname 2>/dev/null)"
fi
[ -z "$Z2C_HOST" ] && Z2C_HOST="$(hostname 2>/dev/null || echo localhost)"

rest_full_url() { # $1=url REST estilo zmmailbox -> URL completa https
        local rel="$1"
        case "$rel" in
                //*) rel="${rel#/}" ;;    # "//?fmt=tgz" -> "/?fmt=tgz" (raiz del buzon)
                /*)  ;;                   # "/Carpeta/?fmt=tgz" tal cual
                *)   rel="/"$rel"" ;;
        esac
        rel="${rel// /%20}"
        echo "https://${Z2C_HOST}:7071/service/home/${mailbox}${rel}"
}

xml_esc() { # $1 -> texto escapado para XML
        local s="$1"
        # ojo: en ${var//pat/repl} el "&" del repl significa "lo casado";
        # para escribir un & literal hay que escaparlo como \&
        s="${s//&/&amp;}" ; s="${s//</\&lt;}" ; s="${s//>/\&gt;}"
        printf '%s' "$s"
}

sed_auth_token() { # $1=xml -> primer authToken (con o sin prefijo de namespace)
        printf '%s' "$1" | sed -n 's/.*<\([A-Za-z0-9]*:\)\{0,1\}authToken>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}authToken>.*/\2/p' | head -n 1
}
sed_auth_token_json() { # $1=salida de "zmsoap --json" -> primer authToken
        printf '%s' "$1" | grep -oE '"authToken"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/'
}

soap_fault() { # $1=xml -> texto del fault (faultstring SOAP 1.1 o Text SOAP 1.2)
        printf '%s' "$1" | tr -d '\n\r' \
          | sed -n -e 's/.*<\([A-Za-z0-9]*:\)\{0,1\}faultstring>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}faultstring>.*/\2/p' \
                    -e 's/.*<\([A-Za-z0-9]*:\)\{0,1\}Text>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}Text>.*/\2/p' \
          | head -n 1
}

soap_admin_auth() { # $1=usuario $2=clave -> imprime token admin; rc!=0 si falla
        local resp body tok motivo
        [ -n "$1" ] && [ -n "$2" ] || return 1
        # OJO (v2.3.4): en el namespace de administracion (urn:zimbraAdmin) el
        # AuthRequest lleva <name>; <account by='name'> es del namespace de
        # USUARIO. Con <account> el servidor no ve ni usuario ni clave y
        # rechaza TODAS las credenciales candidatas (bug v2.3.2/2.3.3).
        body="<soap:Envelope xmlns:soap='http://www.w3.org/2003/05/soap-envelope'><soap:Body><AuthRequest xmlns='urn:zimbraAdmin'><name>$(xml_esc "$1")</name><password>$(xml_esc "$2")</password></AuthRequest></soap:Body></soap:Envelope>"
        resp=$(curl -k -s -S --connect-timeout 20 -m 30 \
                -H 'Content-Type: application/soap+xml; charset=utf-8' \
                --data "$body" "https://${Z2C_HOST}:7071/service/admin/soap/AuthRequest" 2>> "$task_log") || return 1
        tok="$(sed_auth_token "$resp")"
        if [ -z "$tok" ] ; then
                motivo="$(soap_fault "$resp")"
                echo "[curl] el SOAP admin rechazo al usuario '${1}'${motivo:+ (fault: ${motivo})}" >> "$task_log"
                return 1
        fi
        printf '%s' "$tok"
}

admin_auth_token() { # token admin: usa el cache o lo renueva con las credenciales
        [ -n "$Z2C_ADMIN_TOKEN" ] && { printf '%s' "$Z2C_ADMIN_TOKEN" ; return 0 ; }
        Z2C_ADMIN_TOKEN="$(soap_admin_auth "$Z2C_ADMIN_USER" "$Z2C_ADMIN_PASS")" || { Z2C_ADMIN_TOKEN="" ; return 1 ; }
        printf '%s' "$Z2C_ADMIN_TOKEN"
}

resolve_admin_creds() { # valida candidatas EN VIVO; fija Z2C_ADMIN_USER/PASS/TOKEN
        local -a c_u=() c_p=() c_s=()
        local u p i t env_u env_p
        env_u="${Z2C_ADMIN_USER:-}" ; env_p="${Z2C_ADMIN_PASS:-}"
        # 1) override explicito: export/z2c.conf (las variables de entorno
        #    definidas a mano tienen prioridad sobre el conf)
        [ -f "$Z2C/export/z2c.conf" ] && . "$Z2C/export/z2c.conf"
        [ -n "$env_u" ] && Z2C_ADMIN_USER="$env_u"
        [ -n "$env_p" ] && Z2C_ADMIN_PASS="$env_p"
        if [ -n "${Z2C_ADMIN_USER:-}" ] && [ -n "${Z2C_ADMIN_PASS:-}" ] ; then
                c_u+=("$Z2C_ADMIN_USER") ; c_p+=("$Z2C_ADMIN_PASS") ; c_s+=("config manual (conf/entorno)")
        fi
        # 2-4) credenciales de localconfig (las mismas que usan los CLI -z)
        if command -v zmlocalconfig >/dev/null 2>&1 ; then
                u="$(zmlocalconfig -m nokey zimbra_zmprov_adminname 2>/dev/null)"
                [ -n "$u" ] || u="zimbra"
                p="$(zmlocalconfig -m nokey zimbra_zmprov_password 2>/dev/null)"
                if [ -n "$p" ] ; then
                        c_u+=("$u" "zimbra") ; c_p+=("$p" "$p")
                        c_s+=("localconfig zimbra_zmprov_password" "localconfig zimbra_zmprov_password")
                fi
                p="$(zmlocalconfig -m nokey zimbra_ldap_password 2>/dev/null)"
                [ -n "$p" ] && { c_u+=("zimbra") ; c_p+=("$p") ; c_s+=("localconfig zimbra_ldap_password") ; }
                p="$(zmlocalconfig -m nokey ldap_root_password 2>/dev/null)"
                [ -n "$p" ] && { c_u+=("zimbra") ; c_p+=("$p") ; c_s+=("localconfig ldap_root_password") ; }
        fi
        [ ${#c_u[@]} -gt 0 ] || return 1
        for (( i=0 ; i<${#c_u[@]} ; i++ )) ; do
                if t="$(soap_admin_auth "${c_u[$i]}" "${c_p[$i]}")" && [ -n "$t" ] ; then
                        Z2C_ADMIN_USER="${c_u[$i]}" ; Z2C_ADMIN_PASS="${c_p[$i]}" ; Z2C_ADMIN_TOKEN="$t"
                        echo "[curl] autenticacion admin OK (usuario '${Z2C_ADMIN_USER}', credencial: ${c_s[$i]})" >> "$task_log"
                        return 0
                fi
        done
        return 1
}

z2c_delegate_token() { # fija Z2C_DELEG_TOKEN/Z2C_DELEG_VIA (cacheado); rc=0 si exito
        # NOTA: no se llama con $(...): las variables de cache deben quedar
        # en ESTE shell (una subshell las perderia).
        local out out2 tok tokadm body resp motivo
        [ -n "$Z2C_DELEG_TOKEN" ] && return 0
        # 1) SOAP de administracion (v2.3.4, determinista): con el token admin
        #    se pide un DelegateAuthRequest del buzon. Es lo mismo que hace la
        #    consola de administracion con "ver correo como" y lo que hace
        #    zmmailbox -z -m internamente. El token resultante va en la
        #    cookie ZM_AUTH_TOKEN de curl.
        tokadm="$(admin_auth_token)" || tokadm=""
        if [ -n "$tokadm" ] ; then
                body="<soap:Envelope xmlns:soap='http://www.w3.org/2003/05/soap-envelope'><soap:Header><context xmlns='urn:zimbra'><authToken>${tokadm}</authToken></context></soap:Header><soap:Body><DelegateAuthRequest xmlns='urn:zimbraAdmin'><account by='name'>$(xml_esc "$mailbox")</account></DelegateAuthRequest></soap:Body></soap:Envelope>"
                resp=$(curl -k -s -S --connect-timeout 20 -m 60 \
                        -H 'Content-Type: application/soap+xml; charset=utf-8' \
                        --data "$body" "https://${Z2C_HOST}:7071/service/admin/soap/DelegateAuthRequest" 2>> "$task_log")
                tok="$(sed_auth_token "$resp")"
                if [ -n "$tok" ] ; then
                        Z2C_DELEG_TOKEN="$tok" ; Z2C_DELEG_VIA="soap"
                        echo "[curl] token delegado de $mailbox obtenido con SOAP admin (DelegateAuthRequest)" >> "$task_log"
                        return 0
                fi
                motivo="$(soap_fault "$resp")"
                [ -z "$motivo" ] && motivo="$(printf '%s' "$resp" | tr -d '\n\r' | head -c 160)"
                echo "[curl] SOAP DelegateAuthRequest fallo para $mailbox: ${motivo:-sin respuesta}" >> "$task_log"
        else
                echo "[curl] sin token admin: la delegacion por SOAP no esta disponible (se intentara zmsoap de respaldo)" >> "$task_log"
        fi
        # 2) Respaldo: zmsoap -z (usa las mismas credenciales que zmmailbox -z
        #    / zmprov, las de localconfig). Se prueban dos sintaxis (parametro
        #    suelto y ruta) y la salida JSON; si falla, la respuesta queda en
        #    el log para poder diagnosticarlo a distancia.
        if command -v zmsoap >/dev/null 2>&1 ; then
                out="" ; tok=""
                out="$(timeout 120 zmsoap -z DelegateAuthRequest "account=$mailbox" 2>> "$task_log")"
                tok="$(sed_auth_token "$out")"
                if [ -z "$tok" ] ; then
                        out2="$(timeout 120 zmsoap -z "DelegateAuthRequest/account=$mailbox" 2>> "$task_log")"
                        tok="$(sed_auth_token "$out2")"
                        [ -n "$tok" ] && out="$out2"
                fi
                if [ -z "$tok" ] ; then
                        out2="$(timeout 120 zmsoap -z --json DelegateAuthRequest "account=$mailbox" 2>> "$task_log")"
                        tok="$(sed_auth_token_json "$out2")"
                        [ -n "$tok" ] && out="$out2"
                fi
                if [ -n "$tok" ] ; then
                        Z2C_DELEG_TOKEN="$tok" ; Z2C_DELEG_VIA="zmsoap"
                        echo "[curl] token delegado de $mailbox obtenido con zmsoap" >> "$task_log"
                        return 0
                fi
                motivo="$(soap_fault "$out")"
                [ -z "$motivo" ] && motivo="$(printf '%s' "$out" | tr -d '\n\r' | head -c 160)"
                echo "[curl] zmsoap no obtuvo token delegado de $mailbox${motivo:+ (respuesta: $motivo)}" >> "$task_log"
        fi
        return 1
}

CURL_PID=""
curl_auth_opts() { # $1=auth ("basic"|"cookie:TOKEN"|"admincookie:TOKEN") -> opciones en $auth
        auth=()
        case "$1" in
                basic)          if [ -n "$netrc_f" ] ; then
                                        auth=(-n --netrc-file "$netrc_f")
                                else
                                        auth=(-u "${Z2C_ADMIN_USER}:${Z2C_ADMIN_PASS}")
                                fi ;;
                cookie:*)       auth=(-H "Cookie: ZM_AUTH_TOKEN=${1#cookie:}") ;;
                admincookie:*)  auth=(-H "Cookie: ZM_ADMIN_AUTH_TOKEN=${1#admincookie:}") ;;
                *)              return 1 ;;
        esac
}
curl_fetch() { # $1=auth ("basic"|"cookie:TOKEN"|"admincookie:TOKEN") $2=url $3=salida
        local code_f="$3.code" sz pfx auth r now last_draw=0
        curl_auth_opts "$1" || return 1
        rm -f "$3" "$code_f"
        CURL_PID=""
        curl -k -s -S --http1.1 --connect-timeout 30 \
                --speed-limit 1024 --speed-time 600 --retry 2 --retry-delay 5 \
                "${auth[@]}" -o "$3" -w '%{http_code}' "$2" > "$code_f" 2>> "$task_log" &
        CURL_PID=$!
        # progreso en vivo: tamano del archivo mientras baja. El fin de la
        # descarga se comprueba cada 0.2 s (antes 2 s: cada paso diminuto
        # perdia hasta 2 s esperando), pero la barra y el status solo se
        # redibujan cada 2 s para no saturar la terminal ni el monitor.
        while kill -0 "$CURL_PID" 2>/dev/null ; do
                now=$(date +%s)
                if [ $(( now - last_draw )) -ge 2 ] ; then
                        sz=$(stat -c %s "$3" 2>/dev/null || echo 0)
                        pfx="${label%% *} $(human_bytes "$sz")"
                        [ -t 1 ] && draw_progress "$cur" "$total" "$pfx"
                        status_write "$cur" "$total" "$pfx"
                        last_draw="$now"
                fi
                sleep 0.2
        done
        wait "$CURL_PID"
        r=$?
        CURL_PID=""
        return "$r"
}

z2c_metodos() { # metodos de autenticacion disponibles, uno por linea
        if command -v zmsoap >/dev/null 2>&1 || [ -n "${Z2C_ADMIN_TOKEN:-}" ] ; then
                echo "token-delegado"
        fi
        if [ -n "${Z2C_ADMIN_TOKEN:-}" ] ; then
                echo "cookie-admin"
                echo "cookie-usuario"
        fi
        if [ -n "${Z2C_ADMIN_USER:-}" ] && [ -n "${Z2C_ADMIN_PASS:-}" ] ; then
                echo "basic"
        fi
}

curl_rest_get() { # $1=url_rest $2=archivo -> 0=datos 2=vacio(204) 1=error
        local url code crc tok m
        local -a metodos=()
        command -v curl >/dev/null 2>&1 || { echo "[ERROR] curl no esta instalado" >> "$task_log" ; return 1 ; }
        mapfile -t metodos < <(z2c_metodos)
        [ ${#metodos[@]} -gt 0 ] || {
                echo "[ERROR] curl: no hay metodo de autenticacion disponible (sin zmsoap y sin credenciales admin validas)" >> "$task_log"
                echo "[ERROR] define Z2C_ADMIN_USER y Z2C_ADMIN_PASS en $Z2C/export/z2c.conf o ejecuta como usuario zimbra en el servidor" >> "$task_log"
                return 1
        }
        url="$(rest_full_url "$1")"
        crc=1 ; code=""
        for m in "${metodos[@]}" ; do
                case "$m" in
                token-delegado)
                        z2c_delegate_token
                        tok="$Z2C_DELEG_TOKEN"
                        if [ -z "$tok" ] ; then
                                echo "[curl] $m: no se pudo obtener el token delegado de $mailbox" >> "$task_log"
                                crc=1 ; code=""
                                continue
                        fi
                        curl_fetch "cookie:${tok}" "$url" "$2"
                        ;;
                cookie-admin)
                        curl_fetch "admincookie:${Z2C_ADMIN_TOKEN}" "$url" "$2"
                        ;;
                cookie-usuario)
                        curl_fetch "cookie:${Z2C_ADMIN_TOKEN}" "$url" "$2"
                        ;;
                basic)
                        curl_fetch basic "$url" "$2"
                        ;;
                esac
                crc=$?
                code="$(tr -d ' \t\n' < "$2.code" 2>/dev/null)"
                case "$code" in
                        200|204) echo "[curl] descarga OK con el metodo: $m (HTTP $code)" >> "$task_log" ; break ;;
                esac
                echo "[curl] $m -> HTTP ${code:-sin respuesta} (rc=$crc)" >> "$task_log"
        done
        rm -f "$2.code"
        if [ "$crc" -ne 0 ] ; then
                echo "[ERROR] curl termino con codigo $crc al bajar: $url" >> "$task_log"
                return 1
        fi
        case "$code" in
                200) return 0 ;;
                204) return 2 ;;   # buzon/carpeta vacia: no es error
                *)   echo "[ERROR] HTTP $code al bajar: $url (metodos probados: ${metodos[*]})" >> "$task_log" ; return 1 ;;
        esac
}

curl_post_once() { # $1=auth $2=url $3=archivo -> envia el tgz en streaming
        local auth
        curl_auth_opts "$1" || return 1
        curl -k -s -S --http1.1 --connect-timeout 30 -H 'Expect:' \
                "${auth[@]}" --data-binary @"$3" \
                -o /dev/null -w '%{http_code}' "$2" > "$3.z2ccode" 2>> "$task_log"
}

curl_rest_post() { # $1=url_rest $2=archivo -> 0 ok / 1 error (streaming)
        local url code crc tok m
        local -a metodos=()
        command -v curl >/dev/null 2>&1 || return 1
        mapfile -t metodos < <(z2c_metodos)
        [ ${#metodos[@]} -gt 0 ] || { echo "[ERROR] curl: no hay metodo de autenticacion para subir (sin zmsoap y sin credenciales admin validas)" >> "$task_log" ; return 1 ; }
        url="$(rest_full_url "$1")"
        crc=1 ; code=""
        for m in "${metodos[@]}" ; do
                case "$m" in
                token-delegado)
                        z2c_delegate_token
                        tok="$Z2C_DELEG_TOKEN"
                        if [ -z "$tok" ] ; then
                                echo "[curl] $m: no se pudo obtener el token delegado de $mailbox" >> "$task_log"
                                crc=1 ; code=""
                                continue
                        fi
                        rm -f "$2.z2ccode"
                        curl_post_once "cookie:${tok}" "$url" "$2"
                        ;;
                cookie-admin)
                        rm -f "$2.z2ccode" ; curl_post_once "admincookie:${Z2C_ADMIN_TOKEN}" "$url" "$2"
                        ;;
                cookie-usuario)
                        rm -f "$2.z2ccode" ; curl_post_once "cookie:${Z2C_ADMIN_TOKEN}" "$url" "$2"
                        ;;
                basic)
                        rm -f "$2.z2ccode" ; curl_post_once basic "$url" "$2"
                        ;;
                esac
                crc=$?
                code="$(tr -d ' \t\n' < "$2.z2ccode" 2>/dev/null)"
                case "$code" in
                        200|201) echo "[curl] subida OK con el metodo: $m (HTTP $code)" >> "$task_log" ; rm -f "$2.z2ccode" ; return 0 ;;
                        401|403) echo "[curl] $m -> HTTP $code al importar; probando siguiente metodo..." >> "$task_log" ; crc=1 ; code="" ; continue ;;
                        *)        break ;;
                esac
        done
        rm -f "$2.z2ccode"
        if [ "$crc" -ne 0 ] ; then
                echo "[ERROR] curl termino con codigo $crc al importar (POST): $url" >> "$task_log"
                return 1
        fi
        echo "[ERROR] HTTP $code al importar (POST): $url (metodos probados: ${metodos[*]})" >> "$task_log"
        return 1
}

# ==============================================================================
#  MODO ESPECIAL: --test-auth <buzon>
#  Diagnóstico rápido (menos de un minuto) de la autenticación que usan las
#  descargas curl de buzones grandes. No exporta nada: solo comprueba que se
#  puede obtener un token y bajar una carpeta pequeña (Tasks).
# ==============================================================================
if [ "$mode" = "--test-auth" ] ; then
        echo "Z2C z2c_task v$Z2C_TASK_VERSION - prueba de autenticacion para curl"
        echo "Cuenta de prueba : $mailbox"
        echo "Servidor         : https://$Z2C_HOST:7071"
        echo ""
        printf '  curl instalado   : %s\n' "$(command -v curl >/dev/null 2>&1 && echo si || echo NO)"
        printf '  zmsoap instalado : %s\n' "$(command -v zmsoap >/dev/null 2>&1 && echo si || echo NO)"
        echo ""
        if ! command -v curl >/dev/null 2>&1 ; then
                msg_error "ERROR: curl no esta instalado en este servidor."
                exit 1
        fi
        echo "-- 1/3 Token de administrador (credenciales candidatas) --"
        if resolve_admin_creds ; then
                echo "   OK: el SOAP admin acepto al usuario '$Z2C_ADMIN_USER'"
        else
                echo "   (ninguna credencial candidata funciono: no es grave si"
                echo "    zmsoap esta disponible; el token delegado no la necesita)"
        fi
        echo ""
        echo "-- 2/3 Token delegado de $mailbox --"
        if z2c_delegate_token && [ -n "$Z2C_DELEG_TOKEN" ] ; then
                echo "   OK: token delegado obtenido (via $Z2C_DELEG_VIA)"
        else
                echo "   FALLO: no se pudo obtener el token delegado"
                echo "   (cada intento y su respuesta exacta quedan en el log)"
        fi
        echo ""
        echo "-- 3/3 Descarga de prueba (carpeta Tasks, pocos KB) --"
        ta_url="$(rest_full_url '/Tasks/?fmt=tgz')"
        mapfile -t ta_metodos < <(z2c_metodos)
        if [ ${#ta_metodos[@]} -eq 0 ] ; then
                echo "   No hay ningun metodo de autenticacion disponible."
        fi
        for ta_m in "${ta_metodos[@]}" ; do
                ta_auth=""
                case "$ta_m" in
                token-delegado)
                        ta_tok="${Z2C_DELEG_TOKEN}"
                        if [ -z "$ta_tok" ] ; then
                                echo "   - $ta_m: sin token delegado (omitido)"
                                continue
                        fi
                        ta_auth="cookie:${ta_tok}"
                        ;;
                cookie-admin)   ta_auth="admincookie:${Z2C_ADMIN_TOKEN}" ;;
                cookie-usuario) ta_auth="cookie:${Z2C_ADMIN_TOKEN}" ;;
                basic)          ta_auth="basic" ;;
                esac
                if ! curl_auth_opts "$ta_auth" ; then
                        echo "   - $ta_m: no disponible (omitido)"
                        continue
                fi
                ta_code=$(curl -k -s -S --connect-timeout 20 -m 300 "${auth[@]}" \
                        -o /dev/null -w '%{http_code}' "$ta_url" 2>> "$task_log")
                echo "   - $ta_m: HTTP ${ta_code:-sin respuesta}"
                case "$ta_code" in
                        200|204|404)
                                echo ""
                                echo "RESULTADO: AUTENTICACION OK (metodo: $ta_m)."
                                echo "El volcado completo con curl funcionara sin limite de tamano."
                                exit 0
                        ;;
                esac
        done
        echo ""
        msg_error "RESULTADO: la autenticacion curl NO funciona todavia."
        echo "Detalle tecnico en: $task_log"
        echo ""
        echo "Como arreglarlo:"
        echo "  1) Anade al final de $Z2C/export/z2c.conf un admin real del servidor:"
        echo "       Z2C_ADMIN_USER='admin'"
        echo "       Z2C_ADMIN_PASS='clave-del-admin'"
        echo "     (z2c.sh, desde v2.3.4, tambien los pide y los guarda por ti al ejecutarlo)"
        echo "  2) Vuelve a probar:  $0 --test-auth $mailbox"
        echo "     (comprueba que la version de z2c_task sea $Z2C_TASK_VERSION)"
        echo "  3) Si el paso 3 diera 401/403 con todos los metodos, manda la salida"
        echo "     y el log: el siguiente ajuste seria probar el puerto de usuario"
        echo "     (443/8443) en lugar del 7071."
        exit 1
fi

# ==============================================================================
#  PROCESO
# ==============================================================================
echo "==> $mailbox ($mode) [z2c_task v$Z2C_TASK_VERSION]"
echo "[z2c] z2c_task v$Z2C_TASK_VERSION - inicio $(date '+%d/%m/%Y %H:%M:%S')" >> "$task_log"

# ¿Ya estaba completamente procesado? -> SKIP
if [ -f "$done_f" ] && [ "${Z2C_FORCE:-0}" != "1" ] ; then
        echo "[SKIP] $mailbox - completado anteriormente, se omite"
        result_write SKIP 0 0
        exit 0
fi
rm -f "$fail_f"

# --- curl para volcados grandes: metodos de autenticacion disponibles ---------
# (ver la nota completa en la seccion de funciones). Z2C_HAVE_AUTH=1 significa
# que curl puede autenticarse de ALGUNA forma (zmsoap, token admin validado o
# credenciales manuales); en ese caso el volcado completo SIEMPRE usa curl.
Z2C_HAVE_AUTH=0
if command -v curl >/dev/null 2>&1 ; then
        resolve_admin_creds
        command -v zmsoap >/dev/null 2>&1 && Z2C_HAVE_AUTH=1
        [ -n "${Z2C_ADMIN_TOKEN:-}" ] && Z2C_HAVE_AUTH=1
        if [ -n "${Z2C_ADMIN_USER:-}" ] && [ -n "${Z2C_ADMIN_PASS:-}" ] ; then
                Z2C_HAVE_AUTH=1
                # .netrc temporal (chmod 600): la clave no aparece en "ps"
                netrc_f="$(mktemp "${TMPDIR:-/tmp}/z2c-netrc.XXXXXX" 2>/dev/null)" || netrc_f=""
                if [ -n "$netrc_f" ] ; then
                        chmod 600 "$netrc_f" 2>/dev/null
                        printf 'machine %s\nlogin %s\npassword %s\n' "$Z2C_HOST" "$Z2C_ADMIN_USER" "$Z2C_ADMIN_PASS" > "$netrc_f" 2>/dev/null \
                                || { rm -f "$netrc_f" ; netrc_f="" ; }
                fi
        fi
        if [ "$Z2C_HAVE_AUTH" -eq 1 ] ; then
                echo "[curl] autenticacion disponible para volcados grandes (token admin: $([ -n "${Z2C_ADMIN_TOKEN:-}" ] && echo si || echo no), zmsoap: $(command -v zmsoap >/dev/null 2>&1 && echo si || echo no))" >> "$task_log"
        else
                echo "[curl] AVISO: curl esta instalado pero no hay forma de autenticarse (no hay zmsoap ni credenciales admin validas)." >> "$task_log"
                echo "[curl] AVISO: el volcado completo se intentara con zmmailbox, que puede quedarse sin RAM en buzones grandes." >> "$task_log"
                echo "[curl] AVISO: define Z2C_ADMIN_USER y Z2C_ADMIN_PASS en $Z2C/export/z2c.conf para habilitar curl." >> "$task_log"
        fi
fi

is_export=0
case "$mode" in export-*) is_export=1 ;; esac

cur=0
bytes=0
failed=0
fail_msg=""
last_label=""
empty_full=0     # el tgz principal quedo vacio (buzon sin contenido)

status_write 0 "$total" "iniciando"

for step in "${steps[@]}" ; do
        label="${step%%|*}"
        rest="${step#*|}"
        url="${rest%%|*}"
        tplt="${rest#*|}"
        tgz="$dumpdir/${tplt//\{M\}/$mailbox}"
        key="${tgz##*/}"

        # ¿Carpeta ya procesada en una corrida anterior interrumpida?
        if [ -f "$prog_f" ] && grep -qxF "$key" "$prog_f" 2>/dev/null ; then
                cur=$((cur+1))
                [ -f "$tgz" ] && bytes=$(( bytes + $(stat -c %s "$tgz" 2>/dev/null || echo 0) ))
                draw_progress "$cur" "$total" "$label (reanudado)"
                status_write "$cur" "$total" "$label"
                continue
        fi

        # exportar: borrar restos de un intento anterior interrumpido
        [ "$is_export" -eq 1 ] && rm -f "$tgz" "$tgz.part" "$tgz.part.code"
        [ "$is_export" -eq 0 ] && rm -f "$tgz.z2ccode"

        draw_progress "$cur" "$total" "$label..."
        status_write "$cur" "$total" "$label"

        rc=0
        log_sz=0
        empty_now=0
        via="zmmailbox"
        if [ "$is_export" -eq 1 ] ; then
                log_sz=$(stat -c %s "$task_log" 2>/dev/null || echo 0)
                case "$tplt" in
                '{M}.tgz'|'{M}-Trash.tgz')
                        # Volcado COMPLETO del buzon o papelera: con zmmailbox
                        # se cargaria entero en RAM (OutOfMemoryError en
                        # buzones grandes). Se baja con curl directo a disco,
                        # autenticando con token delegado / cookies / Basic.
                        if [ "$Z2C_HAVE_AUTH" -eq 1 ] ; then
                                via="curl"
                                curl_rest_get "$url" "$tgz.part"
                                rc=$?
                                if [ "$rc" -eq 2 ] ; then rc=0 ; empty_now=1 ; fi
                        else
                                # sin curl o sin autenticacion: como antes
                                [ -n "$(command -v curl 2>/dev/null)" ] && \
                                        echo "[AVISO] '$label' con zmmailbox: curl no tiene autenticacion disponible y este buzon puede quedarse sin RAM" >> "$task_log"
                                zmmailbox -z -m "$mailbox" -t 0 getRestURL "$url" > "$tgz.part" 2>> "$task_log"
                                rc=$?
                        fi
                        ;;
                *)
                        if [ "$mode" = "export-trash" ] ; then
                                zmmailbox -z -m "$mailbox" -t 0 gru "$url" > "$tgz.part" 2>> "$task_log"
                                rc=$?
                        else
                                zmmailbox -z -m "$mailbox" -t 0 getRestURL "$url" > "$tgz.part" 2>> "$task_log"
                                rc=$?
                        fi
                        # carpeta demasiado grande para la RAM de zmmailbox: reintento con curl
                        if [ "$rc" -ne 0 ] && [ "$Z2C_HAVE_AUTH" -eq 1 ] && tail -c +$(( log_sz + 1 )) "$task_log" 2>/dev/null | grep -qi 'OutOfMemoryError' ; then
                                echo "[curl] zmmailbox se quedo sin RAM bajando '$label'; reintentando con curl..." >> "$task_log"
                                via="curl"
                                curl_rest_get "$url" "$tgz.part"
                                rc=$?
                                if [ "$rc" -eq 2 ] ; then rc=0 ; empty_now=1 ; fi
                        fi
                        ;;
                esac
        else
                if [ ! -f "$tgz" ] ; then
                        # ¿el origen registró este buzón como vacío? -> nada que importar
                        if origin_says_empty ; then
                                echo "[SKIP] $mailbox - vacio en el origen, no hay tgz que importar"
                                {
                                        echo "buzon: $mailbox"
                                        echo "modo:  $mode"
                                        echo "fecha: $(date)"
                                        echo "nota:  vacio en el origen (sin datos)"
                                } > "$done_f.$$.tmp" && mv -f "$done_f.$$.tmp" "$done_f"
                                rm -f "$prog_f" "$fail_f"
                                result_write SKIP 0 0
                                exit 0
                        fi
                        echo "[ERROR] no existe el archivo tgz: $tgz" >> "$task_log"
                        fail_msg="no existe el archivo: $tgz" ; failed=1 ; last_label="$label" ; break
                fi
                if ! gzip_ok "$tgz" ; then
                        echo "[ERROR] el archivo no es un tgz valido (corrupto o truncado?): $tgz" >> "$task_log"
                        fail_msg="tgz invalido: $tgz" ; failed=1 ; last_label="$label" ; break
                fi
                bytes=$(( bytes + $(stat -c %s "$tgz" 2>/dev/null || echo 0) ))
                log_sz=$(stat -c %s "$task_log" 2>/dev/null || echo 0)
                zmmailbox -z -m "$mailbox" -t 0 postRestURL -u "https://localhost:7071" "$url" "$tgz" >> "$task_log" 2>&1
                rc=$?
                # zmmailbox tambien carga el tgz completo en RAM para subirlo:
                # si se queda sin memoria, enviarlo con curl en streaming.
                if [ "$rc" -ne 0 ] && [ "$Z2C_HAVE_AUTH" -eq 1 ] && tail -c +$(( log_sz + 1 )) "$task_log" 2>/dev/null | grep -qi 'OutOfMemoryError' ; then
                        echo "[curl] zmmailbox se quedo sin RAM importando '$label'; reintentando con curl..." >> "$task_log"
                        via="curl"
                        curl_rest_post "$url" "$tgz"
                        rc=$?
                fi
        fi

        # Carpeta vacia (204 "No Content") o inexistente (404 "Not Found"):
        # zmmailbox lo reporta como error, pero en la exportacion solo
        # significa que no hay nada que volcar; con curl el 204 se detecta
        # directamente por el codigo HTTP (empty_now). No se crea el tgz.
        empty_step=0
        if [ "$is_export" -eq 1 ] ; then
                if [ "$empty_now" -eq 1 ] ; then
                        empty_step=1
                elif [ "$rc" -ne 0 ] ; then
                        step_gone_empty "$log_sz" "$tplt" && empty_step=1
                elif ! gzip_ok "$tgz.part" ; then
                        # rc=0 pero el archivo no es un tgz integro: ¿carpeta
                        # vacia (204) o descarga truncada?
                        step_gone_empty "$log_sz" "$tplt" && empty_step=1
                        if [ "$empty_step" -eq 0 ] ; then
                                rm -f "$tgz.part"
                                echo "[ERROR] el dump de '$label' quedo invalido o truncado (gzip corrupto)" >> "$task_log"
                                fail_msg="dump invalido de '$label'" ; failed=1 ; last_label="$label" ; break
                        fi
                fi
        fi
        if [ "$empty_step" -eq 1 ] ; then
                rm -f "$tgz.part"
                cur=$((cur+1))
                echo "$key" >> "$prog_f"
                draw_progress "$cur" "$total" "$label - vacia"
                status_write "$cur" "$total" "$label"
                case "$tplt" in "{M}.tgz"|"{M}-Trash.tgz") empty_full=1 ;; esac
                continue
        fi

        if [ "$rc" -ne 0 ] ; then
                echo "[ERROR] $via devolvio el codigo $rc en '$label' ($mode)" >> "$task_log"
                fail_msg="$via rc=$rc en '$label'" ; failed=1 ; last_label="$label" ; break
        fi

        if [ "$is_export" -eq 1 ] ; then
                mv -f "$tgz.part" "$tgz"
                bytes=$(( bytes + $(stat -c %s "$tgz" 2>/dev/null || echo 0) ))
        fi

        # registrar el paso completado
        echo "$key" >> "$prog_f"
        cur=$((cur+1))
        draw_progress "$cur" "$total" "$label - OK"
        status_write "$cur" "$total" "$label"
done

secs=$(( $(date +%s) - t0 ))

if [ "$failed" -ne 0 ] ; then
        {
                echo "buzon:  $mailbox"
                echo "modo:   $mode"
                echo "paso:   $last_label"
                echo "error:  $fail_msg"
                echo "fecha:  $(date)"
        } > "$fail_f"
        [ -t 1 ] && printf '\n'
        msg_error "[ERROR] $mailbox - no se pudo procesar ($fail_msg)"
        result_write FAIL "$secs" "$bytes"
        exit 1
fi

# exito -> marcador done (escritura atomica)
{
        echo "buzon:    $mailbox"
        echo "modo:     $mode"
        echo "fecha:    $(date)"
        echo "segundos: $secs"
        echo "bytes:    $bytes"
        if [ "$empty_full" -eq 1 ] ; then echo "vacio: si" ; fi
} > "$done_f.$$.tmp" && mv -f "$done_f.$$.tmp" "$done_f"
rm -f "$prog_f" "$fail_f"

[ -t 1 ] && printf '\n'
echo "[OK] $mailbox - completado ($total/$total pasos, $(human_bytes $bytes), $(human_secs $secs))"
result_write OK "$secs" "$bytes"
exit 0
