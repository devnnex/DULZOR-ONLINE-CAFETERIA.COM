const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const { harness } = require('./helpers/dulzor-gas.cjs');

test('importa los 38 productos con fotos individuales y aplica el precio de agua o leche', () => {
  const app = harness();
  const root = path.join(__dirname, '..');
  vm.runInContext(fs.readFileSync(path.join(root, 'appscript/ImportarMenuDulzor.gs'), 'utf8'), app.context);

  assert.equal(app.context.IMPORTAR_MENU_DULZOR().productosAgregados, 38);
  const {products, toppings} = app.call('dp_get_catalog', {}, '');
  assert.equal(products.length, 38);
  assert.equal(new Set(products.map(product => product.category)).size, 8);
  assert.equal(new Set(products.map(product => product.image_path)).size, 38);
  for (const product of products) {
    assert.match(product.id, /^[0-9a-f-]{36}$/);
    assert.ok(fs.existsSync(path.join(root, 'images', product.image_path)), product.name);
  }

  for (const [name, water, milk] of [
    ['Maracuyá', 8000, 10000],
    ['Guanábana', 8000, 10000],
    ['Tamarindo', 8000, 10000],
    ['Maracumango', 9000, 11000]
  ]) {
    const product = products.find(item => item.name === name);
    const base = product.modifiers[0];
    assert.equal(base.required, true);
    for (const [optionName, price] of [['En agua', water], ['En leche', milk]]) {
      const option = toppings.find(item => item.kind === base.source && item.name === optionName);
      const order = app.order(product, {subtotal: price, items: [{
        productId: product.id, quantity: 1, unitPrice: price, selectionIds: {[base.id]: [option.id]}
      }]});
      assert.equal(app.call('createOrder', {order}).total, price);
    }
  }

  const original = products.find(product => product.name === 'Americano');
  app.save('products', {...original, price: 6000});
  const retry = app.context.IMPORTAR_MENU_DULZOR();
  assert.equal(retry.productosAgregados, 0);
  assert.equal(retry.opcionesAgregadas, 0);
  assert.equal(app.call('dp_get_catalog', {}, '').products.find(product => product.id === original.id).price, 6000);
});
