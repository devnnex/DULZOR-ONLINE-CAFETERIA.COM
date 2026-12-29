const { test } = require('node:test');
const assert = require('node:assert/strict');
const { harness } = require('./helpers/dulzor-gas.cjs');

test('el horario se publica y bloquea nuevos pedidos fuera de servicio', () => {
  const app = harness();
  const product = app.product();
  let localTime = '1 20:00';
  app.context.Utilities.formatDate = () => localTime;
  const empty = Array(7).fill(null);
  const days = [{start:'20:00',end:'01:00'}, ...empty.slice(1)];

  assert.equal(app.call('dp_save_store_hours', {days}, 'waiter').ok, false);
  assert.equal(app.call('dp_save_store_hours', {days: [{start:'25:00',end:'13:00'}, ...empty.slice(1)]}).ok, false);
  assert.equal(app.call('dp_save_store_hours', {days}).ok, true);
  assert.deepEqual(app.call('dp_get_catalog', {}, '').storeHours.days, days);

  const order = app.order(product);
  assert.equal(app.call('createOrder', {order}, '').ok, true);
  localTime = '2 00:59';
  assert.equal(app.call('createOrder', {order:app.order(product)}, '').ok, true);
  localTime = '2 01:00';
  assert.equal(app.call('createOrder', {order:app.order(product)}, '').code, 'STORE_CLOSED');
  assert.equal(app.call('createOrder', {order}, '').duplicate, true);
  assert.equal(app.call('dp_save_store_hours', {days:empty}).ok, true);
  localTime = '7 12:00';
  assert.equal(app.call('createOrder', {order:app.order(product)}, '').code, 'STORE_CLOSED');
});
