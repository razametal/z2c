#!/bin/bash

# Developed by Anahuac de Paula Gil <anahuac@anahuac.eu> @2023
# Licensed unde GPL V3
# v2.4.0 - Optimizacion: (1) al inicio se comprueba que curl y parallel
#          esten instalados (si falta alguno se pide instalarlo y se sale;
#          lo mismo hacen z2c_run.sh, z2c_task.sh y restore.sh); (2) z2c_run.sh
#          ordena la cola de mayor a menor tamano de buzon usando el uso de
#          quota que este script ya exporta (3a columna de quotas_DOM.txt;
#          getQuotaUsage da "cuenta limite usado") y detalla el espacio por
#          cuenta al final; (3) z2c_task.sh v2.4.0 comprueba el fin de cada
#          descarga cada 0.2 s en vez de 2 s (las carpetas diminutas dejaban
#          de perder hasta 2 s por paso).
# v2.3.5 - La ruta por defecto de los volcados (/opt/Z2C/export/buzones o la
#          guardada en export/z2c.conf) SE CREA al final de la configuración
#          con mkdir -p, y si no se puede crear el script aborta con error
#          claro (antes solo avisaba). z2c_run.sh y z2c_task.sh también la
#          crean solos al exportar y ya no preguntan "donde están los dumps"
#          si pueden usar el conf o el defecto.
# v2.3.4 - NUEVO: z2c.sh ya NO pregunta la ruta de los volcados: por defecto
#          /opt/Z2C/export/buzones (o la que ya este guardada en
#          export/z2c.conf). Ahora pide el usuario y la clave del admin del
#          servidor Zimbra (entrada oculta, verificada EN VIVO contra el SOAP
#          admin; Enter conserva la guardada) y escribe en export/z2c.conf:
#            EXPORT_PATH='/opt/Z2C/export/buzones'
#            Z2C_ADMIN_USER='usuario-admin'
#            Z2C_ADMIN_PASS='clave-del-admin'
#          (chmod 600, porque contiene la clave). Es lo que usa z2c_task.sh
#          para autenticar las descargas curl de buzones grandes (fix del
#          OutOfMemoryError de zmmailbox). OJO: el archivo es export/z2c.conf
#          (SIN "s"): es el que leen z2c_task.sh y z2c_run.sh. Ademas el
#          script hace "cd" a su propio directorio para poder lanzarse desde
#          cualquier ruta, y anade al usuario y la clave al volcado de
#          diagnostico: z2c_task.sh --test-auth <buzon>.
# v2.3.3 - fix: la descarga curl de buzones grandes replicaba mal la
#          autenticacion (Basic primero -> HTTP 401 en muchos servidores).
#          Ahora el PRIMER metodo es el token delegado del buzon pedido con
#          zmsoap -z (las mismas credenciales que zmmailbox -z, que ya
#          funcionan), igual que hace zmmailbox -z -m; respaldos: token admin
#          en cookie ZM_ADMIN_AUTH_TOKEN / ZM_AUTH_TOKEN y Basic. Nuevo modo
#          de diagnostico: "z2c_task.sh --test-auth <buzon>" (pre-flight en
#          <1 min). El log de cada buzon indica la version del z2c_task.
# v2.3.2 - fix: la descarga curl de buzones grandes fallaba con HTTP 401
#          (autenticaba al admin "zimbra" con zimbra_ldap_password, que no
#          es su clave de SOAP/REST): ahora las credenciales se validan EN
#          VIVO contra el SOAP admin y se prueba zimbra_zmprov_password,
#          zimbra_ldap_password, ldap_root_password o Z2C_ADMIN_USER/
#          Z2C_ADMIN_PASS de export/z2c.conf; la descarga usa un .netrc
#          temporal (la clave no aparece en "ps") y si Basic se rechaza
#          reintenta con token admin y luego con token delegado del buzon
# v2.3.1 - fix: carpetas vacias del origen (204/404) ya no son error;
#          buzones totalmente vacios marcados "vacio: si"; importacion en
#          una sola pasada por buzon; corregido el redibujo del marco de
#          progreso (no se acumulan lineas "Ctrl-C...")
# v2.3.0 - improved version: resumable mailbox export/restore, per-mailbox
#          progress bar and final summary (see z2c_run.sh / z2c_task.sh)

version="2.4.0"
error_message="printf '\e[1;31m%s\e[0m\n'"

echo "Iniciando Z2C"
mkdir -p export

# Location of this Z2C installation
Z2C_DIR="$(cd "$(dirname "$0")" && pwd)"
# Se ejecuta desde su propio directorio aunque se lance desde otra ruta
# (el script trabaja con rutas relativas export/...)
cd "$Z2C_DIR" || { $error_message "ERROR: no se pudo entrar al directorio $Z2C_DIR" ; exit 1 ; }

# New helper scripts must be executable
for f in z2c_task.sh z2c_run.sh ; do
        [ -f "$Z2C_DIR/$f" ] && chmod +x "$Z2C_DIR/$f"
done

# User
if [ -d /opt/zextras ] ; then
        if [ "$(whoami)" != "zextras" ] ; then
                $error_message "ERROR: Z2C debe ejecutarse como usuario zextras"
                exit 1
        fi
        method="c2c"
fi
if [ -d /opt/zimbra ] ; then
        if [ "$(whoami)" != "zimbra" ] ; then
                $error_message "ERROR: Z2C debe ejecutarse como usuario zimbra"
                exit 1
        fi
        method="z2c"
fi

# Required tools: curl (big-mailbox streaming dumps; zmmailbox dies of
# OutOfMemoryError without it) and parallel (documented way to run the
# generated scripts). If any is missing, ask to install and exit.
missing_deps=""
for dep in curl parallel ; do
        command -v "$dep" >/dev/null 2>&1 || missing_deps="$missing_deps $dep"
done
if [ -n "$missing_deps" ] ; then
        $error_message "ERROR: faltan programas requeridos:$missing_deps"
        echo ""
        echo "Instalalos (como root) y vuelve a ejecutar Z2C. Por ejemplo:"
        echo "  Debian/Ubuntu:  apt-get install$missing_deps"
        echo "  RHEL/CentOS:    yum install$missing_deps    (parallel viene del repositorio EPEL)"
        echo "  openSUSE:       zypper install$missing_deps"
        exit 1
fi

# Just for single-server
single_or_multi=`zmprov gas mailbox | wc -l`
if [ "$single_or_multi" -gt 1 ] ; then
        $error_message "ERROR: Z2C esta hecho para migrar SOLO servidores unicos (single-server)"
        exit 1
fi


# Loading variables
source ~/bin/zmshutil
zmsetvars

DOMS=`ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -b '' -LLL '(&(!(zimbraIsSystemResource=TRUE))(objectClass=zimbraDomain))' | grep zimbraDomainName | cut -d" " -f2`

# ACCOUNTS ------------------------------------------------------------------
echo "Exportando cuentas..."
>export/accounts.ldif
for DOM in $DOMS ; do
       mkdir -p export/$DOM
       dom_base="ou=people,dc=`echo $DOM | sed s/\\\./,dc=/g`"
       ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -b $dom_base -LLL "(&(!(zimbraIsSystemResource=TRUE))(objectClass=zimbraAccount))" | tee export/$DOM/accounts_$DOM.ldif >> export/accounts.ldif
done
# ---------------------------------------------------------------------------

# SELECTED ACCOUNTS ---------------------------------------------------------
if [ -f selected_accounts ] ; then
        echo "Exportando cuentas seleccionadas..."
        >export/accounts_selected.ldif
        for DOM in $DOMS ; do
                mkdir -p export/$DOM
                dom_base="ou=people,dc=`echo $DOM | sed s/\\\./,dc=/g`"
                for saccount in $(cat selected_accounts | grep "@$DOM") ; do
                        ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -b $dom_base -LLL "(&(!(zimbraIsSystemResource=TRUE))(objectClass=zimbraAccount)(mail=$saccount))" | tee export/$DOM/accounts_selected_$DOM.ldif >> export/accounts_selected.ldif
                done
        done
fi
# ---------------------------------------------------------------------------

# PASSWORDS -----------------------------------------------------------------
echo "Exportando contrasenas..."
>export/passwords.ldif
>export/passwords_import.ldif

for DOM in $DOMS ; do
        >export/$DOM/passwords_import_$DOM.ldif
        >export/$DOM/script_import_PW.sh
        dom_base="ou=people,dc=`echo $DOM | sed s/\\\./,dc=/g`"
        ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -b $dom_base -LLL "(&(!(zimbraIsSystemResource=TRUE))(objectClass=zimbraAccount)(mail=*@$DOM))" userPassword | tee export/$DOM/passwords_$DOM.ldif >> export/passwords.ldif

        IFS='
'
        while read -r line ; do
                if [ "$line" != "" ] ; then
                        echo $line >> export/passwords_import.ldif
                        echo $line >> export/$DOM/passwords_import_$DOM.ldif
                        test_dn=$(echo "$line" | grep "^dn: ")
                        if [ ! -z "$test_dn" ] ; then
                                echo "changetype: modify" >> export/passwords_import.ldif
                                echo "changetype: modify" >> export/$DOM/passwords_import_$DOM.ldif
                                echo "replace: userPassword" >> export/passwords_import.ldif
                                echo "replace: userPassword" >> export/$DOM/passwords_import_$DOM.ldif
                        fi
                else
                        echo "" >> export/passwords_import.ldif
                        echo "" >> export/$DOM/passwords_import_$DOM.ldif
                fi

        done < export/$DOM/passwords_$DOM.ldif

        echo "#! /bin/bash" > export/$DOM/script_import_PW.sh
        echo "if [ \"\$(whoami)\" != \"zextras\" ] ; then echo \"Ejecutame como usuario zextras\" ; exit ; fi" >> export/$DOM/script_import_PW.sh
        echo "source ~/bin/zmshutil" >> export/$DOM/script_import_PW.sh
        echo "zmsetvars" >> export/$DOM/script_import_PW.sh
        echo "ldapmodify -x -H ldap://\$zimbra_server_hostname -D \$zimbra_ldap_userdn -w \$zimbra_ldap_password -f passwords_import_$DOM.ldif" >> export/$DOM/script_import_PW.sh
        chmod +x export/$DOM/script_import_PW.sh
done

echo "#! /bin/bash" > export/script_import_PW.sh
echo "if [ \"\$(whoami)\" != \"zextras\" ] ; then echo \"Ejecutame como usuario zextras\" ; exit ; fi" >> export/script_import_PW.sh
echo "source ~/bin/zmshutil" >> export/script_import_PW.sh
echo "zmsetvars" >> export/script_import_PW.sh
echo "ldapmodify -x -H ldap://\$zimbra_server_hostname -D \$zimbra_ldap_userdn -w \$zimbra_ldap_password -f passwords_import.ldif" >> export/script_import_PW.sh
chmod +x export/script_import_PW.sh

# ---------------------------------------------------------------------------

# QUOTAS --------------------------------------------------------------------
echo "Exportando cuotas..."
zmprov getQuotaUsage `zmhostname` > /tmp/z2z_quotas.txt
>export/script_import_quota.txt
>export/users.txt
for DOM in $DOMS ; do
        mkdir -p export/$DOM
        >export/$DOM/script_import_quota_$DOM.txt
        >export/$DOM/users_$DOM.txt

        grep "@$DOM " /tmp/z2z_quotas.txt | sort > export/$DOM/quotas_$DOM.txt
        oldIFS=$IFS
        IFS='
'
        for USERQUOTA_DATA in `cat export/$DOM/quotas_$DOM.txt` ; do
                DOM_USER=`echo $USERQUOTA_DATA | cut -d" " -f1`
                DOM_USERQUOTA=`echo $USERQUOTA_DATA | cut -d" " -f2`
                echo "ma $DOM_USER zimbraMailQuota $DOM_USERQUOTA" | tee -a export/$DOM/script_import_quota_$DOM.txt >> export/script_import_quota.txt
                echo "$DOM_USER" | tee -a export/$DOM/users_$DOM.txt >> export/users.txt
        done
        IFS=$oldIFS
done
# ---------------------------------------------------------------------------


# ALIASES -------------------------------------------------------------------
echo "Exportando alias..."
> export/aliases.ldif
for DOM in $DOMS ; do
        mkdir -p export/$DOM
        dom_base="ou=people,dc=`echo $DOM | sed s/\\\./,dc=/g`"
        ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password  -b $dom_base -LLL '(&(!(uid=root))(!(uid=postmaster))(objectclass=zimbraAlias))' | tee export/$DOM/aliases_$DOM.ldif >> export/aliases.ldif
done
# ---------------------------------------------------------------------------

# LISTS ---------------------------------------------------------------------
echo "Exportando listas de distribucion..."
> export/lists.ldif
for DOM in $DOMS ; do
        mkdir -p export/$DOM
        dom_base="ou=people,dc=`echo $DOM | sed s/\\\./,dc=/g`"
        ldapsearch -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password  -b $dom_base -LLL "(|(objectclass=zimbraGroup)(objectclass=zimbraDistributionList))" | tee export/$DOM/lists_$DOM.ldif >> export/lists.ldif
done
# ---------------------------------------------------------------------------

# Dealing with Hostname -----------------------------------------------------
read -p "El servidor de destino tendra un hostname diferente? (s/n) " new_hostname_menu
case "$new_hostname_menu" in
        s|S|si|y|Y|yes )
                read -p "Escribe el nuevo hostname: " new_hostname
                if [ -z "$new_hostname" ] ; then echo "el hostname no puede estar vacio..." ; exit 1 ; fi
                echo "Reemplazando hostname..."
                sed -i s/$zimbra_server_hostname/$new_hostname/g export/accounts*.ldif
                sed -i s/$zimbra_server_hostname/$new_hostname/g export/lists*.ldif
                for DOM in $DOMS ; do
                        sed -i s/$zimbra_server_hostname/$new_hostname/g export/$DOM/accounts*.ldif
                        sed -i s/$zimbra_server_hostname/$new_hostname/g export/$DOM/lists*.ldif
                done
        ;;
        n|N )
                echo "No se modifica el hostname..."
        ;;
        *)
                echo "No se modifica el hostname..."
        ;;
esac
# ---------------------------------------------------------------------------

# Mailboxes scripts ---------------------------------------------------------
echo "Creando listas de buzones, scripts y configuracion..."

# --- ruta de los volcados + credenciales admin -> export/z2c.conf ------------
# La ruta de los volcados YA NO SE PREGUNTA: por defecto /opt/Z2C/export/buzones
# (o la que ya este guardada en export/z2c.conf). El usuario y la clave del
# admin SI se preguntan (entrada oculta, verificada EN VIVO contra el SOAP
# admin): z2c_task.sh los necesita para autenticar las descargas curl de los
# buzones grandes (zmmailbox carga el tgz COMPLETO en RAM y muere con
# OutOfMemoryError).
default_export_path="/opt/Z2C/export/buzones"
conf_export_path="" ; conf_admin_user="" ; conf_admin_pass=""
if [ -f export/z2c.conf ] ; then
        . export/z2c.conf
        conf_export_path="${EXPORT_PATH:-}"
        conf_admin_user="${Z2C_ADMIN_USER:-}"
        conf_admin_pass="${Z2C_ADMIN_PASS:-}"
fi
export_path="${conf_export_path:-$default_export_path}"

xml_esc() { # $1 -> texto escapado para XML
        local s="$1"
        # ojo: en ${var//pat/repl} el "&" del repl significa "lo casado";
        # para escribir un & literal hay que escaparlo como \&
        s="${s//&/&amp;}" ; s="${s//</\&lt;}" ; s="${s//>/\&gt;}"
        printf '%s' "$s"
}

soap_admin_check() { # $1=usuario $2=clave -> rc=0 OK; imprime el motivo al fallar
        local resp tok fault
        resp=$(curl -k -s -S --connect-timeout 15 -m 25 \
                -H 'Content-Type: application/soap+xml; charset=utf-8' \
                --data "<soap:Envelope xmlns:soap='http://www.w3.org/2003/05/soap-envelope'><soap:Body><AuthRequest xmlns='urn:zimbraAdmin'><name>$(xml_esc "$1")</name><password>$(xml_esc "$2")</password></AuthRequest></soap:Body></soap:Envelope>" \
                "https://${zimbra_server_hostname}:7071/service/admin/soap/AuthRequest" 2>/dev/null) \
                || { echo "sin respuesta del SOAP admin" ; return 1 ; }
        tok="$(printf '%s' "$resp" | sed -n 's/.*<\([A-Za-z0-9]*:\)\{0,1\}authToken>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}authToken>.*/\2/p' | head -n 1)"
        if [ -n "$tok" ] ; then return 0 ; fi
        fault="$(printf '%s' "$resp" | tr -d '\n\r' | sed -n -e 's/.*<\([A-Za-z0-9]*:\)\{0,1\}faultstring>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}faultstring>.*/\2/p' -e 's/.*<\([A-Za-z0-9]*:\)\{0,1\}Text>\([^<]*\)<\/\([A-Za-z0-9]*:\)\{0,1\}Text>.*/\2/p' | head -n 1)"
        echo "${fault:-el SOAP admin no devolvio authToken}"
        return 1
}

sh_quote() { # $1 -> 'valor' seguro para escribir en z2c.conf
        local s="$1"
        printf "'%s'" "${s//\'/\'\\\'\'}"
}

admin_user="$conf_admin_user" ; admin_pass="$conf_admin_pass"
[ -n "${zimbra_server_hostname:-}" ] || zimbra_server_hostname="$(hostname 2>/dev/null || echo localhost)"
echo ""
if [ -n "$admin_user" ] ; then
        echo "Credenciales de admin para los volcados curl de buzones grandes (Enter = conservar las guardadas)"
else
        echo "Escribe el usuario y la clave del admin de Zimbra (z2c_task.sh los usa"
        echo "para autenticar las descargas curl de buzones grandes; deja el usuario"
        echo "vacio para omitir - tambien se prueban las credenciales de localconfig)"
fi
admin_verified=0
for intento in 1 2 3 ; do
        printf "Usuario admin de Zimbra"
        [ -n "$admin_user" ] && printf " [%s]" "$admin_user"
        printf ": "
        read -r new_admin_user
        [ -n "$new_admin_user" ] && admin_user="$new_admin_user"
        if [ -z "$admin_user" ] ; then
                admin_user="" ; admin_pass=""
                echo "  (sin usuario admin: no se guardaran credenciales)"
                break
        fi
        if [ "$admin_user" = "$conf_admin_user" ] && [ -n "$conf_admin_pass" ] ; then
                printf "Clave del admin [Enter = conservar la guardada]: "
        else
                printf "Clave del admin (entrada oculta): "
        fi
        read -rs new_admin_pass
        printf "\n"
        [ -n "$new_admin_pass" ] && admin_pass="$new_admin_pass"
        if [ -z "$admin_pass" ] ; then
                echo "  ERROR: la clave no puede estar vacia"
                continue
        fi
        if command -v curl >/dev/null 2>&1 && [ -n "$zimbra_server_hostname" ] ; then
                printf "  Comprobando credenciales contra https://%s:7071 ... " "$zimbra_server_hostname"
                motivo="$(soap_admin_check "$admin_user" "$admin_pass")"
                if [ $? -eq 0 ] ; then
                        echo "OK"
                        admin_verified=1
                        break
                fi
                echo "RECHAZADAS"
                [ -n "$motivo" ] && echo "  Motivo: $motivo"
        else
                echo "  (curl no disponible: credenciales guardadas sin comprobacion en vivo)"
                break
        fi
done
if [ -n "$admin_user" ] && [ "$admin_verified" -ne 1 ] ; then
        echo "  AVISO: las credenciales NO quedaron verificadas por el servidor"
        echo "  (rechazadas o comprobacion imposible); se guardan igualmente y"
        echo "  z2c_task.sh tambien probara sus candidatas de localconfig."
fi
echo ""

# Guardar ruta + credenciales (OJO: export/z2c.conf, SIN "s": es el archivo
# que leen z2c_task.sh / z2c_run.sh en ambos servidores). Contiene la clave
# del admin: chmod 600.
{
        echo "# z2c.conf - generado por z2c.sh $(date '+%d/%m/%Y %H:%M')"
        echo "# contiene la clave del admin: mantenlo privado (chmod 600)"
        echo "EXPORT_PATH=$(sh_quote "$export_path")"
        if [ -n "$admin_user" ] && [ -n "$admin_pass" ] ; then
                echo "Z2C_ADMIN_USER=$(sh_quote "$admin_user")"
                echo "Z2C_ADMIN_PASS=$(sh_quote "$admin_pass")"
        fi
} > export/z2c.conf
chmod 600 export/z2c.conf 2>/dev/null
# La ruta de los volcados SE CREA aqui (defecto: /opt/Z2C/export/buzones).
# Si no se puede crear, abortar: sin ella las descargas no tienen donde ir.
if ! mkdir -p "$export_path" 2>/dev/null ; then
        $error_message "ERROR: no se pudo crear el directorio de volcados $export_path"
        $error_message "       Revisa permisos y espacio en disco, o cambia EXPORT_PATH en:"
        $error_message "       $Z2C_DIR/export/z2c.conf"
        exit 1
fi
echo "Los volcados de los buzones iran a: $export_path (directorio listo)"
echo "Configuracion guardada en $Z2C_DIR/export/z2c.conf (chmod 600)"
[ -n "$admin_user" ] && echo "  Z2C_ADMIN_USER='$admin_user'  Z2C_ADMIN_PASS=(oculta)"
echo ""

# Global mailbox list (system accounts filtered out)
zmprov -l gaa | grep -v -E "admin|virus-|ham.|spam.|galsync" > export/mailboxes.txt

# Scripts are now ONE LINE PER MAILBOX: each line calls z2c_task.sh, which is
# resumable, shows a curl-like progress bar and records what is already done.
# They still can be run with:  parallel -j4 < export/script_export_FULL.sh
# Each line finds the LOCAL z2c_task.sh (current dir, /opt/Z2C, or the path
# used at generation time) and takes the dumps dir from export/z2c.conf,
# so they keep working when Z2C lives in the same place on both servers.
>export/script_export_FULL.sh ; >export/script_import_FULL.sh ; >export/script_export_TRASH.sh ; > export/script_import_TRASH.sh
>/tmp/z2c_seen_doms.$$

gen_task_line() { # $1=modo  $2=buzon
        printf 'T="$PWD/z2c_task.sh" ; [ -x "$T" ] || T="/opt/Z2C/z2c_task.sh" ; [ -x "$T" ] || T="%s/z2c_task.sh" ; "$T" %s "%s"\n' \
                "$Z2C_DIR" "$1" "$2"
}

while read -r mailbox ; do
        [ -z "$mailbox" ] && continue
        mailbox_dom=`echo "$mailbox" | cut -d\@ -f2 | cut -d" " -f1`
        mkdir -p "export/$mailbox_dom"

        # per-domain files: create/truncate only the first time we see the domain
        if ! grep -qxF "$mailbox_dom" /tmp/z2c_seen_doms.$$ ; then
                echo "$mailbox_dom" >> /tmp/z2c_seen_doms.$$
                > "export/$mailbox_dom/mailboxes_$mailbox_dom.txt"
                > "export/$mailbox_dom/script_export_FULL.sh"
                > "export/$mailbox_dom/script_import_FULL.sh"
                > "export/$mailbox_dom/script_export_TRASH.sh"
                > "export/$mailbox_dom/script_import_TRASH.sh"
        fi

        # global scripts
        gen_task_line export-full  "$mailbox" >> export/script_export_FULL.sh
        gen_task_line import-full  "$mailbox" >> export/script_import_FULL.sh
        gen_task_line export-trash "$mailbox" >> export/script_export_TRASH.sh
        gen_task_line import-trash "$mailbox" >> export/script_import_TRASH.sh

        # per-domain scripts and lists
        gen_task_line export-full  "$mailbox" >> "export/$mailbox_dom/script_export_FULL.sh"
        gen_task_line import-full  "$mailbox" >> "export/$mailbox_dom/script_import_FULL.sh"
        gen_task_line export-trash "$mailbox" >> "export/$mailbox_dom/script_export_TRASH.sh"
        gen_task_line import-trash "$mailbox" >> "export/$mailbox_dom/script_import_TRASH.sh"
        echo "$mailbox" >> "export/$mailbox_dom/mailboxes_$mailbox_dom.txt"
done < export/mailboxes.txt

rm -f /tmp/z2c_seen_doms.$$
chmod +x export/script_export_FULL.sh export/script_import_FULL.sh export/script_export_TRASH.sh export/script_import_TRASH.sh 2>/dev/null
for DOM in $DOMS ; do
        chmod +x export/$DOM/script_export_FULL.sh export/$DOM/script_import_FULL.sh export/$DOM/script_export_TRASH.sh export/$DOM/script_import_TRASH.sh 2>/dev/null
done
# ---------------------------------------------------------------------------

if [ "$method" = "c2c" ] ; then
        echo ""
        # Carbonio Databases---------------------------------------------------------
        echo "Creando scripts de exportacion y restauracion de PostgreSQL..."
        echo "sudo -u postgres pg_dump -a --inserts --disable-triggers --no-owner --no-privileges -T db_info carbonio-files-db | gzip > $export_path/carbonio-files-db.sql.gz" > export/script_postgresql_export.sh
        echo "sudo -u postgres pg_dump -a --inserts --disable-triggers --no-owner --no-privileges -T flyway_schema_history carbonio-tasks-db | gzip > $export_path/carbonio-tasks-db.sql.gz" >> export/script_postgresql_export.sh
        echo "sudo -u postgres pg_dump -a --inserts --disable-triggers --no-owner --no-privileges -T database_version -T mongoose_cluster_id carbonio-message-dispatcher-db | gzip > $export_path/carbonio-message-dispatcher-db.sql.gz" >> export/script_postgresql_export.sh
        echo "sudo -u postgres pg_dump -a --inserts --disable-triggers --no-owner --no-privileges -n chats -T chats.flyway_schema_history carbonio-ws-collaboration-db | gzip > $export_path/carbonio-ws-collaboration-db.sql.gz" >> export/script_postgresql_export.sh

        >export/script_postgresql_import.sh
        for db in carbonio-files-db carbonio-message-dispatcher-db carbonio-tasks-db carbonio-ws-collaboration-db; do
                echo "gunzip -c $export_path/${db}.sql.gz > $export_path/${db}.sql" >> export/script_postgresql_import.sh
                echo "sed -i 's/);$/) ON CONFLICT DO NOTHING;/g' $export_path/${db}.sql" >> export/script_postgresql_import.sh
                echo "sudo -u postgres psql ${db} < $export_path/${db}.sql" >> export/script_postgresql_import.sh
        done

        chmod +x export/script_postgresql_export.sh export/script_postgresql_import.sh

        echo "Recuerda copiar carbonio-storages de /opt/zextras al nuevo servidor"
        echo ""
fi

echo "Z2C ha terminado..."
echo ""
echo "Siguientes pasos en ESTE servidor (origen) - volcar los buzones:"
echo "  cd $Z2C_DIR && ./z2c_run.sh export -j4"
echo "  (papelera opcional: ./z2c_run.sh export-trash -j4)"
echo "  (la forma antigua sigue funcionando: parallel -j4 < export/script_export_FULL.sh)"
echo ""
echo "Prueba previa de la autenticacion curl (recomendada):"
echo "  $Z2C_DIR/z2c_task.sh --test-auth <buzon>"
echo ""
echo "Despues copia toda la carpeta Z2C al servidor de destino y ejecuta restore.sh"
echo ""
