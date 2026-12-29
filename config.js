// Conexión compartida por la carta, caja, mesas y meseros.
(() => {
  const APPS_SCRIPT_URL = 'https://script.google.com/macros/s/AKfycbx27gvkbQg5ssvFnePt8ODMyQOQb9wOUGmrpqI08VIW1uDISOCyh75IGa-KSE5_Fgkl/exec';
  window.DULZOR_CONFIG = Object.freeze({
    supabaseUrl: 'https://zwguroyjngzrdbdwvzkg.supabase.co',
    supabaseAnonKey: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Inp3Z3Vyb3lqbmd6cmRiZHd2emtnIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODMyODkyMTgsImV4cCI6MjA5ODg2NTIxOH0.JGzaXCojcgN_9aW_93v-Uj1Dw522yhbdX93tJNaE0kM',
    whatsappNumbers: Object.freeze([]), // Números del negocio con indicativo de país.
    packagingFees: Object.freeze({}), // Tarifas opcionales. Deben coincidir con DP_PACKAGING_FEES en Code.gs.
    appsScriptUrl: APPS_SCRIPT_URL
  });
})();
