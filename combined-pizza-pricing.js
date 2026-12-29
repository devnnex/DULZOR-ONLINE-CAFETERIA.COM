// Shared with Apps Script: keep the marked block identical in Code.gs.
// BEGIN COMBINED PIZZA PRICING
var DulzorCombinedPricing = (function () {
  function key(value) {
    return String(value || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').trim().toLowerCase();
  }
  function isCombined(source) { return key(source) === 'tamano pizza combinada'; }
  function isFlavor(source) { return key(source) === 'sabor pizza combinada'; }
  function price(group, option, groups, selections, toppings) {
    var base = Number(option.price) || 0;
    if (!isCombined(group.source)) return base;
    var surcharge = 0;
    (groups || []).filter(function (entry) { return isFlavor(entry.source); }).forEach(function (entry) {
      var selected = selections[entry.id] || [];
      (toppings || entry.options || []).forEach(function (flavor) {
        if (selected.indexOf(flavor.id) === -1) return;
        surcharge = Math.max(surcharge, Number(flavor.surcharge ?? flavor.price) || 0);
      });
    });
    return base + surcharge;
  }
  return {isCombined:isCombined, isFlavor:isFlavor, price:price};
})();
// END COMBINED PIZZA PRICING
if (typeof module === 'object' && module.exports) module.exports = DulzorCombinedPricing;
