/**
 * Añade al catálogo web los productos de la carta de Dulzor.
 * Copiar como archivo de script adicional y ejecutar IMPORTAR_MENU_DULZOR.
 */
function IMPORTAR_MENU_DULZOR() {
  var spreadsheet = ensureSystemReady_();
  var menu = [
    ['Frappés', [
      ['frappe-oreo', 'Frappé de Oreo', 14000, 'Bebida fría y cremosa a base de hielo con galletas Oreo.'],
      ['frappe-cafe', 'Frappé de café', 14000, 'Café y hielo en una mezcla suave y cremosa.'],
      ['frappe-arequipe', 'Frappé de arequipe Alpina', 14000, 'Bebida fría y cremosa con el dulce sabor del arequipe Alpina.'],
      ['frappe-vainilla', 'Frappé de vainilla', 14000, 'Bebida cremosa a base de hielo con delicado sabor a vainilla.'],
      ['frappe-chocorramo', 'Frappé de Chocorramo', 15000, 'Bebida fría y cremosa con el inconfundible sabor de Chocorramo.']
    ]],
    ['Bebidas calientes', [
      ['americano', 'Americano', 5000, 'Café de aroma especial y sabor intenso.'],
      ['capuchino', 'Capuchino', 8000, 'Espresso con leche vaporizada y espuma cremosa.'],
      ['capuchino-vainilla', 'Capuchino de vainilla', 10000, 'Capuchino cremoso con un delicado toque de vainilla.'],
      ['affogato', 'Affogato', 13000, 'Helado de vainilla bañado con un shot de espresso caliente.']
    ]],
    ['Cafés fríos', [
      ['ice-latte', 'Ice Latte', 12000, 'Espresso, leche fría y hielo.'],
      ['ice-caramel-macchiato', 'Ice Caramel Macchiato', 15000, 'Espresso, leche fría, vainilla y caramelo.'],
      ['ice-latte-dalgona', 'Ice Latte Dalgona', 13000, 'Leche fría con café batido, suave y espumoso.'],
      ['iced-marshmallow-latte', 'Iced Marshmallow Latte', 14000, 'Espresso, leche fría y un toque dulce de malvavisco.']
    ]],
    ['Sodas explosivas', [
      ['soda-maracuya', 'Soda de Maracuyá', 13000, 'Refrescante soda de maracuyá con perlas explosivas.'],
      ['soda-blueberry', 'Soda Blueberry', 13000, 'Soda fría con notas dulces de arándanos y perlas explosivas.'],
      ['soda-frutos-rojos', 'Soda de Frutos Rojos', 13000, 'Soda refrescante con mezcla de frutos rojos y perlas explosivas.']
    ]],
    ['Jugos naturales', [
      ['jugo-maracuya', 'Maracuyá', 8000, 'En agua o en leche.', 10000],
      ['jugo-mandarina', 'Mandarina', 9000, 'En agua.'],
      ['jugo-guanabana', 'Guanábana', 8000, 'En agua o en leche.', 10000],
      ['jugo-tamarindo', 'Tamarindo', 8000, 'En agua o en leche.', 10000],
      ['jugo-maracumango', 'Maracumango', 9000, 'En agua o en leche.', 11000],
      ['limonada-natural', 'Limonada natural', 7000, 'En agua.']
    ]],
    ['Tortas', [
      ['torta-limon-arandanos', 'Limón y arándanos', 14000, 'Torta suave con frosting de queso crema.'],
      ['torta-tres-leches', 'Tres leches', 11000, 'Bizcocho esponjoso bañado en mezcla de tres leches.'],
      ['torta-zanahoria-nueces', 'Zanahoria y nueces', 13000, 'Torta húmeda rellena de frosting de queso crema.'],
      ['torta-chocolate', 'Chocolate', 14000, 'Bizcocho de chocolate con relleno de chocolate.'],
      ['torta-chocolate-arequipe', 'Chocolate y arequipe', 14000, 'Torta de chocolate con relleno de arequipe.'],
      ['torta-red-velvet', 'Red Velvet', 14000, 'Torta aterciopelada con frosting de queso crema.'],
      ['torta-birthday-cake', 'Birthday Cake', 14000, 'Torta de vainilla con relleno de chocolate blanco.']
    ]],
    ['Postres', [
      ['cheesecake-maracuya', 'Cheesecake de maracuyá', 13000, 'Cremoso cheesecake con cubierta de maracuyá.'],
      ['cheesecake-frutos-rojos', 'Cheesecake de frutos rojos', 13000, 'Cheesecake con una dulce mezcla de frutos rojos.'],
      ['cheesecake-bocadillo-queso', 'Cheesecake de bocadillo y queso', 13000, 'Cremoso cheesecake con bocadillo y queso.'],
      ['cheesecake-arandanos', 'Cheesecake de arándanos', 13000, 'Cheesecake con cubierta de arándanos.'],
      ['flan', 'Flan', 10000, 'Postre tradicional de textura suave y cremosa.']
    ]],
    ['Sándwiches brioche', [
      ['brioche-pollo-champinones', 'Pollo y champiñones', 23000, 'Pollo cremoso, champiñones, jamón y queso.'],
      ['brioche-carne', 'Carne', 23000, 'Carne, jamón, queso y vegetales frescos.'],
      ['brioche-huevo', 'Huevo', 19000, 'Huevo revuelto, jamón, queso, lechuga, tomate y salsa de la casa.'],
      ['brioche-elvis', 'Elvis', 21000, 'Tocineta crujiente, crema de maní y mermelada de frutos rojos.']
    ]]
  ];

  return dpWithLock_(function () {
    var products = dpRows_('products');
    var toppings = dpRows_('toppings');
    var productRows = [];
    var toppingRows = [];
    var skipped = 0;
    var position = products.reduce(function (highest, product) {
      return Math.max(highest, product.sort_order + 1);
    }, 0);

    var hasProduct = function (id, name, category) {
      return products.some(function (product) {
        return product.id === id || (normalizeSearch_(product.name) === normalizeSearch_(name)
          && normalizeSearch_(product.category) === normalizeSearch_(category));
      });
    };

    menu.forEach(function (section) {
      var category = section[0];
      section[1].forEach(function (entry) {
        var slug = entry[0], name = entry[1], price = entry[2], description = entry[3], milkPrice = entry[4];
        var id = dulzorMenuId_('producto:' + slug);
        if (hasProduct(id, name, category)) {
          skipped++;
          return;
        }

        var modifiers = [];
        if (milkPrice) {
          var source = 'Base de jugos Dulzor (+' + (milkPrice - price) + ')';
          modifiers.push({id:'base', name:'Preparación', source:source, required:true, min:1, max:1, usePrice:true});
          [['agua', 'En agua', 0], ['leche', 'En leche', milkPrice - price]].forEach(function (base, index) {
            var optionId = dulzorMenuId_('preparacion:' + (milkPrice - price) + ':' + base[0]);
            var exists = toppings.some(function (option) { return option.id === optionId; });
            if (!exists) {
              toppings.push({id:optionId});
              toppingRows.push([optionId, base[1], source, base[2], true, index, 1]);
            }
          });
        }
        productRows.push([id, name, category, price, '', 'catalogo/' + slug + '.webp', description, '', false, true, position++, JSON.stringify(modifiers), 1]);
      });
    });

    // Las opciones se escriben primero para que ningún producto quede con un grupo vacío.
    appendRows_(spreadsheet.getSheetByName(DP_TABLES.toppings.name), toppingRows);
    appendRows_(spreadsheet.getSheetByName(DP_TABLES.products.name), productRows);
    SpreadsheetApp.flush();
    dpInvalidateCatalog_();
    var result = {productosAgregados:productRows.length, opcionesAgregadas:toppingRows.length, productosExistentes:skipped};
    console.log(JSON.stringify(result));
    return result;
  });
}

function dulzorMenuId_(key) {
  // El identificador debe ser estable entre importaciones y válido para las comandas de Supabase.
  var hex = Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, 'menu-dulzor:' + key)
    .slice(0, 16).map(function (byte) { return (byte & 255).toString(16).padStart(2, '0'); }).join('');
  return [hex.slice(0,8), hex.slice(8,12), '8'+hex.slice(13,16), '8'+hex.slice(17,20), hex.slice(20)].join('-');
}
