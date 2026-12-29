# Dulzor · Carta y caja

Carta y pedidos en línea, administración, inventario, caja, comandas de meseros y servicio QR en mesa. La instalación empieza con carta, barrios, usuarios y operaciones vacíos. Efectivo es el único medio de pago inicial.

## 1. Supabase

En el **SQL Editor** del proyecto nuevo `zwguroyjngzrdbdwvzkg`, ejecuta una sola vez el contenido completo de [supabase/INSTALAR.sql](supabase/INSTALAR.sql). El archivo reúne el esquema, los permisos, las funciones de negocio, Storage y Realtime en una transacción.

Desde la vista previa local, abre `admin.html` y crea el primer **Jefe** enseguida. Después puedes configurar el negocio, las mesas y el resto de los usuarios.

## 2. Google Sheets y Apps Script

1. Abre la [hoja del nuevo negocio](https://docs.google.com/spreadsheets/d/1DEt5o9j2yWqA_IBsT-lleOs6Ky4bn77KgClZVcz_n5A/edit) con una cuenta que pueda editarla. Crea su proyecto desde **Extensiones → Apps Script** y pega el contenido completo de [appscript/Code.gs](appscript/Code.gs).
2. Ejecuta `CONFIGURAR_SISTEMA` y autoriza los permisos solicitados. Se crean las pestañas para catálogo, pagos, barrios, pedidos, ventas e inventario. En la pestaña `Configuracion`, agrega el origen de la web a `ORIGENES_PERMITIDOS` y ejecuta `GUARDAR_CONFIGURACION`.
3. Selecciona **Implementar → Nueva implementación → Aplicación web**. Ejecuta como propietario y habilita el acceso para **Cualquier persona**. Abre la nueva URL `/exec` y comprueba que devuelva `"ok": true`. [Guía de Google Apps Script](https://developers.google.com/apps-script/guides/web#deploy_a_script_as_a_web_app)
4. Pega esa URL como `APPS_SCRIPT_URL` en [config.js](config.js), que ya contiene la URL y la clave pública `anon` de Supabase. Si el negocio recibe pedidos por WhatsApp, configura `whatsappNumbers` con el indicativo de país.

## 3. Cargar y publicar

### Importar la carta de Dulzor

En el mismo proyecto de Apps Script, agrega un archivo de tipo **Secuencia de comandos** llamado `ImportarMenuDulzor` y copia [ImportarMenuDulzor.gs](appscript/ImportarMenuDulzor.gs). Guarda y ejecuta **`IMPORTAR_MENU_DULZOR`** una vez desde el editor. El registro indica cuántos productos y opciones se agregaron. Puedes repetirlo sin duplicar productos existentes ni sobrescribir sus ediciones.

La carta se lee automáticamente desde `Menu_Web` y `Adicionales_Web`. Las fotos ilustrativas individuales se sirven con la web desde `images/catalogo/`. Publica esta versión de la web y usa **Actualizar menú** si tenías la carta abierta durante la importación. La URL `/exec` existente puede seguir leyendo las hojas con esta carga.

### Operación y alojamiento

En **Administración → Marca → Horario de la tienda en línea** puedes configurar aperturas y cierres de lunes a domingo. Desmarca los días sin servicio. Si el cierre es anterior a la apertura, el turno continúa hasta el día siguiente. La hora corresponde a la zona del negocio, configurada en Apps Script.

Para activar esta función en una instalación existente, reemplaza `Code.gs` en Apps Script y actualiza la implementación actual a una **nueva versión**, conservando la URL `/exec`. La carta permanece abierta todo el día hasta guardar el primer horario.

- `npm ci` y `npm run dev` abren la vista previa en `http://127.0.0.1:4173`. En Windows también puedes usar `VISTA-PREVIA.cmd`.
- En `admin.html`, carga productos, opciones, barrios y métodos de pago. Si usas pizzas combinadas, configura el precio de cada tamaño y el recargo de cada sabor en la carta. Se aplica el mayor recargo entre los sabores elegidos. El empaque empieza en cero. Si lo cobras, configura los importes en `packagingFees` de `config.js` y en `DP_PACKAGING_FEES` de `Code.gs` antes de publicar.
- Verifica un pedido de prueba, su recepción en caja y una comanda desde `mesero.html`. `mesa.html` recibe los enlaces de mesa generados desde el panel.
- Ejecuta `npm run build` y publica el contenido de `dist/` en tu alojamiento web.
