# Z2C (Anahuac's Zimbra To Carbonio) — v2.4.0

## Author

Developed by Anahuac de Paula Gil <anahuac@anahuac.eu> @2023

- Original blog post and probably updates: [https://www.anahuac.eu/zimbra-to-carbonio-z2c/](https://www.anahuac.eu/zimbra-to-carbonio-z2c/)

## License

Licensed under GPL V3

## Installation

Z2C is a quite simple pair of scripts to export LDAP data from an origin Zimbra or Carbonio server and import it on a brand new Zimbra or Carbonio server. Its goal is to migrate accounts and help to dump and restore mailboxes from one server to another.

As simple as it is, there is no need to install anything. Just run the scripts:

1. `z2c.sh` to export it all from the original server
2. Copy the `Z2C` folder to the new server
3. Fix its permissions on the new server
4. `restore.sh` to import it on the new server

Those steps will export users, aliases, and lists from the origin server and import them to the destination server.

### Mailboxes

Once you have all domains, accounts, aliases, and lists imported on the new server, it's time to dump mailboxes on the original server, copy them to the new one, and then restore them there.

Z2C makes it pretty easy for you, creating a full set of scripts:

- `script_export_FULL.sh`: A list of `zmmailbox` commands to dump all mailboxes.
- `script_export_TRASH.sh`: A list of `zmmailbox` commands to dump the Trash folder, because it's not dumped on the regular command and some users can't live without their Trash =)
- `script_import_FULL.sh`: A list of `zmmailbox` commands to restore all mailboxes.
- `script_import_TRASH.sh`: A list of `zmmailbox` commands to restore the Trash folder, because it's not restored on the regular command and some users can't live without their Trash =)
- `script_import_quota.txt`: A list of `zmprov` commands to restore all account quotas if you need it.
- `users.txt`: A list of users to keep at hand in case you want to script anything `#nerdfeelings`.

### Parallel

You may consider installing and running those scripts using `parallel` to make dumps and restores faster.  
Those scripts are great, but they may take quite a long time to run if you have hundreds or thousands of accounts, so being able to run many at the same time in a non-stop way is faster, by far.

Just take care not to do too many at the same time, as your server may not be able to deal with the overload. We suggest using between 3 and 5 simultaneous dumps/restores, but feel free to test it out.

This is how you use it:

```bash
parallel -j4 < script
```

- `-j4`: where `4` is the number of processes it will run at the same time.
- `script`: the name of the file with the list of commands you want to process.

### Tips & Tricks

Sometimes `zmmailbox` aborts processing with a "timeout" error despite the fact we're using the `-t0` flag option.  
The workaround is to change the `socket_so_timeout` option to a very high value before starting to import those mailbox dumps and restore its default value when it's over:

```bash
zmlocalconfig -e socket_so_timeout=99999999
zmlocalconfig --reload
```

Then import it all.

To restore default values, run:

```bash
zmlocalconfig -e socket_so_timeout=30000
zmlocalconfig --reload
```

### Enjoy!

Wish it helps!  
Enjoy!

---

# Versión mejorada (v2.4.0): Exportación / Restauración reanudable, con progreso y resumen

## Modificaciones realizadas por

Guillermo Vicente Salas Macias <gsalas@mantareys.com> @2026

Esta versión agrega mejoras pensadas para migraciones grandes:

1. **Exportación reanudable:** si el servidor viejo se apaga en mitad del volcado, vuelves a ejecutar el mismo comando y continúa donde se quedó (por buzón e incluso por carpeta).
2. **Restauración reanudable:** si el servidor nuevo se apaga en mitad de la restauración, los buzones ya restaurados se detectan y se omiten. Ya no se duplican buzones ni se desperdicia espacio en disco.
3. **Barra de progreso** estilo `curl -#` por cada buzón en curso y barra global, en tiempo real.
4. **Resumen final detallado:** cuántos buzones se procesaron, cuántos `OK`, cuántos con error, cuántos se omitieron, cuánto dato se movió y el **detalle del espacio ocupado/restaurado por cuenta**.
5. **Optimizaciones en v2.4.0:**
   - **Verificación de dependencias al inicio:** todos los scripts (`z2c.sh`, `z2c_run.sh`, `z2c_task.sh`, `restore.sh`) comprueban que `curl` y `parallel` estén instalados antes de comenzar.
   - **Cola ordenada de mayor a menor tamaño:** `z2c_run.sh` usa las cuotas exportadas (`export/*/quotas_*.txt`) para procesar primero los buzones más grandes y evitar cuellos de botella al final de la migración.
   - **Transferencias más ágiles:** `z2c_task.sh` comprueba el fin de cada descarga `curl` cada `0.2 s` (en vez de cada `2 s`), eliminando esperas innecesarias en carpetas pequeñas.

## Archivos nuevos

| Archivo | Descripción |
| :--- | :--- |
| `z2c_task.sh` | Procesa **un** buzón (exporta o restaura), guarda el avance en marcadores y dibuja su barra de progreso. |
| `z2c_run.sh` | Lanza `z2c_task.sh` en masa con `N` trabajadores, cola ordenada por tamaño, barra global, reanudación y resumen final. Reemplaza a `parallel` (aunque puedes seguir usándolo). |

## Cómo funciona la reanudación (marcadores)

| Ruta | Significado |
| :--- | :--- |
| `export/done/<modo>/<buzon>.ok` | Buzón totalmente procesado. |
| `export/progress/<modo>/<buzon>.steps` | Carpetas ya procesadas. |
| `export/failed/<modo>/<buzon>.err` | Último error de ese buzón. |

> Para las importaciones se usa la misma estructura bajo `import_state/`.  
> Si una corrida se interrumpe, simplemente ejecuta de nuevo el mismo comando: lo ya completado se salta automáticamente.

## Carpetas vacías (importante)

Cuando una carpeta del origen está **vacía**, Zimbra responde `204 No Content` (o `404 Not Found` si la carpeta no existe en esa cuenta) y `zmmailbox` lo reporta como error. Para Z2C **no es error**:

- La carpeta se marca como hecha (sin crear `.tgz`) y se continúa.
- Un buzón totalmente vacío se exporta con la nota `vacio: si`.
- En la restauración, ese buzón se omite automáticamente (`SKIP`).

La importación se hace en **una sola pasada** por buzón (el `.tgz` completo con `resolve=skip`, igual que el Z2C original), evitando importar dos veces las mismas carpetas.

## Buzones grandes (transferencia con `curl`)

`zmmailbox` carga el volcado **completo** de un buzón en la RAM de su JVM (`getRestURL`/`postRestURL`): con buzones de cientos de MiB muere con `java.lang.OutOfMemoryError: Java heap space` (pasa justo en el paso *Buzón completo*, después de exportar bien Calendar/Contacts/etc.).

**Solución automática incluida:**

- El volcado completo del buzón y la papelera se bajan con `curl` directo a disco (*streaming*, sin límite de tamaño), autenticando con las credenciales de administrador (o las de `localconfig`); la descarga muestra en vivo cuántos MiB lleva.
- Si una carpeta individual también se queda sin RAM, se reintenta sola con `curl`.
- En la restauración, si `zmmailbox` se queda sin RAM subiendo un `.tgz` grande, se reintenta enviándolo con `curl` en *streaming*.
- Todos los `.tgz` se verifican con `gzip -t` antes de aceptarlos: detecta descargas truncadas o copias corruptas.
- Si el servidor rechazara un método de autenticación, el script prueba automáticamente los métodos de respaldo (token delegado vía SOAP admin, `zmsoap`, cookies y HTTP Basic).

### Autenticación de las descargas con `curl` (v2.4.0)

Los métodos se prueban **en orden** hasta que uno funcione; el primero es exactamente lo que hace `zmmailbox -z -m` (que ya funciona en tu servidor para Calendar/Contacts/Tasks):

1. **`token-delegado`:** token delegado del buzón, pedido por SOAP admin (`DelegateAuthRequest` con el token admin) y, como respaldo, con `zmsoap -z` (las mismas credenciales de los CLI). La descarga se hace con la cookie `ZM_AUTH_TOKEN`, igual que `zmmailbox`.
   > **Nota técnica:** el `AuthRequest` de administración (`urn:zimbraAdmin`) usa `<name>` y no `<account>`, asegurando la validación correcta de las credenciales contra el SOAP admin.
2. **`cookie-admin`:** token admin en la cookie `ZM_ADMIN_AUTH_TOKEN`.
3. **`cookie-usuario`:** token admin en la cookie `ZM_AUTH_TOKEN`.
4. **`basic`:** HTTP Basic con credenciales admin (`.netrc` temporal con `chmod 600`, la clave no aparece en `ps`).

El token admin se valida **en vivo** contra el SOAP admin (puerto `7071`) probando, en orden:

1. `Z2C_ADMIN_USER` + `Z2C_ADMIN_PASS` definidas en `export/z2c.conf` (o como variables de entorno al lanzar `z2c_run.sh`). Si las pones en `z2c.conf`, recuerda que esa carpeta viaja entre servidores: protege sus permisos (`chown zimbra:zimbra`, `chmod 600`).
2. `zimbra_zmprov_adminname` + `localconfig` `zimbra_zmprov_password` (la que usan `zmmailbox -z` / `zmsoap -z`).
3. `zimbra` + `localconfig` `zimbra_ldap_password`.
4. `zimbra` + `localconfig` `ldap_root_password`.

**Cada** intento queda anotado en el log del buzón (`log/export-full/...`): qué método funcionó o qué *fault* SOAP devolvió el servidor si falló, así se diagnostica a distancia sin volver a tocar el servidor.

### Prueba previa de autenticación (recomendado, < 1 minuto)

Antes de lanzar la exportación completa puedes comprobar que la autenticación `curl` funciona para un buzón concreto:

```bash
./z2c_task.sh --test-auth usuario@dominio.com
```

- Si sale `RESULTADO: AUTENTICACION OK`, puedes lanzar la corrida con tranquilidad.
- Si falla, el propio comando te dice qué probar (y el detalle queda en `log/test-auth.log`). También comprueba el hostname que usa: debe coincidir con `zmlocalconfig zimbra_server_hostname`.

> **NOTA:** cada log de buzón empieza con una línea `[z2c] z2c_task v2.4.0`; sirve para verificar qué versión está corriendo realmente el servidor:
> ```bash
> grep -m1 'z2c_task v' log/export-full/usuario@dominio.com.log
> ```

## Procedimiento nuevo

### En el servidor VIEJO

```bash
sudo apt install parallel curl -y
curl -L -o Z2C-v2.4.0.tar.gz https://nube.masnet.ec/s/kZktWzSiPPPiG5C/download
sudo mv Z2C-v2.4.0.tar.gz /opt/
cd /opt
sudo tar zvxf Z2C-v2.4.0.tar.gz
sudo chown -R zimbra:zimbra /opt/Z2C
sudo chmod +x /opt/Z2C/{z2c.sh,z2c_run.sh,z2c_task.sh,restore.sh}

su - zimbra
cd /opt/Z2C

./z2c.sh                         # LDAP + generación de scripts; pide el admin
                                 # Ruta por defecto de volcados: /opt/Z2C/export/buzones
./z2c_run.sh export -j4          # Vuelca TODOS los buzones (mayor a menor tamaño)
./z2c_run.sh export-trash -j4    # (Opcional) papeleras

# Forma antigua equivalente:
# parallel -j4 < export/script_export_FULL.sh
```

### Copiar al servidor NUEVO (igual que siempre)

```bash
sudo scp -r /opt/Z2C administrador@192.168.0.12:/home/administrador/
```

### En el servidor NUEVO

```bash
sudo apt install parallel curl -y
sudo mv /home/administrador/Z2C /opt/
sudo chown -R zimbra:zimbra /opt/Z2C/
sudo chmod +x /opt/Z2C/{z2c.sh,z2c_run.sh,z2c_task.sh,restore.sh}

su - zimbra
cd /opt/Z2C

./restore.sh                                # Dominios, cuentas, alias, listas
zmlocalconfig -e socket_so_timeout=99999999
zmlocalconfig --reload
./z2c_run.sh import -j4                     # Restauración reanudable
./z2c_run.sh import-trash -j4               # (Opcional)
zmlocalconfig -e socket_so_timeout=30000
zmlocalconfig --reload
zmprov < export/script_import_quota.txt     # (Opcional) cuotas
```

## Acciones y opciones de `z2c_run.sh`

### Acciones

| Acción | Descripción |
| :--- | :--- |
| `export` | Vuelca TODOS los buzones (reanudable). |
| `import` | Restaura TODOS los buzones (reanudable). |
| `export-trash` | Vuelca la papelera (`Trash`) de todos los buzones. |
| `import-trash` | Restaura la papelera. |
| `summary` | Estado por modo (completados / pendientes / errores). |
| `mark` | Marca buzones como completados sin procesarlos. |
| `unmark` | Quita marcadores para forzar su reproceso. |

### Opciones

| Opción | Descripción |
| :--- | :--- |
| `-j N` | Trabajadores simultáneos (defecto `4`; recomendado `3-5`). |
| `-p DIR` | Directorio de los dumps (defecto: `export/z2c.conf` o `export/buzones`). |
| `-f FILE` | Lista de buzones (defecto: `export/mailboxes.txt`). |
| `-y` | No pedir confirmación. |

### Ejemplos

```bash
# Cómo vamos en general
z2c_run.sh summary

# Estado de la restauración
z2c_run.sh summary import

# Marcar buzones como ya restaurados sin tocarlos (útil si ya los restauraste a mano)
z2c_run.sh mark import-full u1@dom.com u2@dom.com

# Borrar sus marcadores para que se vuelvan a procesar
z2c_run.sh unmark import-full u1@dom.com
```

## Variables de entorno

| Variable | Descripción |
| :--- | :--- |
| `Z2C_FORCE=1` | Reprocesa todo, incluso lo marcado como terminado. |

## Notas importantes

- **No ejecutes dos `z2c_run.sh` a la vez** sobre los mismos datos.
- Si vuelves a copiar la carpeta `Z2C` desde el servidor viejo, **no borres el directorio `import_state/`** del servidor nuevo: ahí están los marcadores de la restauración (si lo borras, perderías el avance y se re-importaría todo).
- Los buzones que den error no detienen la corrida: aparecen en el resumen final y se reintentan en la siguiente ejecución.
- Los scripts para `parallel` (`script_export_FULL.sh`, `script_import_FULL.sh`, `script_export_TRASH.sh`, `script_import_TRASH.sh`) siguen funcionando igual que antes, solo que ahora cada línea es un buzón completo y traen la reanudación incluida. Con `z2c_run.sh` ya no necesitas `parallel` para la ejecución, aunque se exige como dependencia instalada del kit.
- Si un buzón quedó restaurado a medias (por ejemplo, se cortó la luz justo en medio de ese buzón), al reanudar se repite solo la carpeta que estaba en curso; el resto del buzón se da por bueno. Si notas duplicados en ese buzón, puedes vaciarlo (`zmmailbox -z -m buzon ef /Inbox`, etc.), desmarcarlo con `z2c_run.sh unmark import-full <buzon>` y volver a restaurarlo.
