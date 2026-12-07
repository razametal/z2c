#!/bin/bash

# Developed by Anahuac de Paula Gil <anahuac@anahuac.eu> @2023
# Licensed unde GPL V3
# v1.1 - fix: shebang roto ("#/bin/bash" -> "#!/bin/bash") y chequeo de que
#        curl y parallel esten instalados antes de importar nada (si falta
#        alguno se pide instalarlo y se sale; los mismos requisitos que en
#        el servidor origen: z2c.sh / z2c_run.sh / z2c_task.sh v2.4.0).

version="1.1"
error_message="printf '\e[1;31m%s\e[0m\n'"
session=`date +"%d_%b_%Y-%H-%M"`
session_log="z2c-$session.log"

# Loading variables
source ~/bin/zmshutil
zmsetvars

# User
if [ -d /opt/zextras ] ; then
        if [ "$(whoami)" != "zextras" ] ; then
                $error_message "ERROR: restore.sh debe ejecutarse como usuario zextras"
                exit 1
        fi
fi
if [ -d /opt/zimbra ] ; then
        if [ "$(whoami)" != "zimbra" ] ; then
                $error_message "ERROR: restore.sh debe ejecutarse como usuario zimbra"
                exit 1
        fi
fi

# Required tools: curl (big-mailbox streaming uploads; zmmailbox dies of
# OutOfMemoryError without it) and parallel (to run the generated import
# scripts). If any is missing, ask to install and exit.
missing_deps=""
for dep in curl parallel ; do
        command -v "$dep" >/dev/null 2>&1 || missing_deps="$missing_deps $dep"
done
if [ -n "$missing_deps" ] ; then
        $error_message "ERROR: faltan programas requeridos:$missing_deps"
        echo ""
        echo "Instalalos (como root) y vuelve a ejecutar restore.sh. Por ejemplo:"
        echo "  Debian/Ubuntu:  apt-get install$missing_deps"
        echo "  RHEL/CentOS:    yum install$missing_deps    (parallel viene del repositorio EPEL)"
        echo "  openSUSE:       zypper install$missing_deps"
        exit 1
fi

# Hostname match test

ldif_hostname=`grep zimbraMailHost export/accounts.ldif | uniq | awk '{print $2}'`
if [ "$zimbra_server_hostname" != "$ldif_hostname" ]; then
        $error_message "ERROR: el hostname local no coincide con el de los archivos ldif"
        exit 1
fi

# Importing
echo ""
echo "Importando cuentas..."
echo "Registros disponibles en $session_log"
echo ""
read -p "Quieres importar un solo dominio o todos? (uno/todos) " choice
mkdir -p log
case "$choice" in
uno|one )
        read -p "Escribe el dominio que quieres crear e importar: " domain
        if [ ! -d export/$domain ] ; then
                $error_message "ERROR: el dominio $domain no existe en \"export\""
                exit 1
        fi
        #if [ ! -f export/$domain/accounts_$domain.ldif ] || [ -z export/$domain/accounts_$domain.ldif ] ; then
		if [ ! -s "export/$domain/accounts_$domain.ldif" ] ; then
                $error_message "ERROR: el archivo ldif de cuentas esta vacio o no existe"
                exit 1
        fi
        echo "Creando el dominio $domain..."
        zmprov cd $domain >/dev/null 2>/dev/null

        echo "Importando cuentas..."
        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/$domain/accounts_$domain.ldif &>> log/$session_log
        echo "Importando alias..."
        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/$domain/aliases_$domain.ldif &>> log/$session_log
        echo "Importando listas de distribucion..."
        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/$domain/lists_$domain.ldif &>> log/$session_log

        echo "Hecho!"
;;
todos|all )
        read -p "Se crearan TODOS los dominios y se importaran todas las cuentas: (s/N) " doall
        case "$doall" in
                s|S|si|y|Y|yes )
echo "Creando dominios..."
                        >/tmp/z2zc_domains
                        for dir in export/*/ ; do
                                [ -d "$dir" ] || continue
                                domain="$(basename "$dir")"
                                # Ignora carpetas internas (buzones, done, failed, progress, etc.)
                                [ -f "export/$domain/accounts_${domain}.ldif" ] || continue
                                echo "  - $domain"
                                echo "cd $domain" >> /tmp/z2zc_domains
                        done
                        cat /tmp/z2zc_domains | zmprov >/dev/null 2>/dev/null
                        rm -f /tmp/z2zc_domains

                        echo "Importando cuentas..."
                        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/accounts.ldif &>> log/$session_log
                        echo "Importando alias..."
                        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/aliases.ldif &>> log/$session_log
                        echo "Importando listas de distribucion..."
                        ldapadd -c -x -H ldap://$zimbra_server_hostname -D $zimbra_ldap_userdn -w $zimbra_ldap_password -f export/lists.ldif &>> log/$session_log

                        echo "Hecho!"
                ;;
                n|N|no ) exit 0;;
                * ) echo "Saliendo..." ;;
        esac
;;
* ) echo "Saliendo..." ;;
esac
