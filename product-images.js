(() => {
  'use strict';
  function example() { return './images/product-placeholder.svg'; }
  function isBundled(path) {
    return /^catalogo\/[a-z0-9-]+\.webp$/.test(String(path || ''));
  }
  function ownUrl(product={}) {
    const saved=String(product.image_url||'').trim();if(saved)return saved;
    const path=String(product.image_path||'').trim().replace(/^\/+/,''),origin=window.DULZOR_CONFIG?.supabaseUrl;
    if (isBundled(path)) return `./images/${path}`;
    return path&&origin?`${origin.replace(/\/+$/,'')}/storage/v1/object/public/product-images/${path.split('/').map(encodeURIComponent).join('/')}`:'';
  }
  function hasOwn(product={}) {return Boolean(ownUrl(product));}
  function resolve(product={}) {return ownUrl(product)||example(product);}
  // Una descarga por URL durante la sesión. La caché HTTP/SW conserva los bytes.
  const loaded=new Map(),queue=[];let running=0;
  function drain(){
    while(running<4&&queue.length){
      const {url,finish}=queue.shift();running++;
      const photo=new Image();photo.decoding='async';
      const done=ok=>{photo.onload=null;photo.onerror=null;running--;finish(ok);drain();};
      photo.onload=()=>done(true);photo.onerror=()=>done(false);photo.src=url;
    }
  }
  function preload(products=[]){
    const urls=[...new Set(products.filter(product=>product.available!==false).map(resolve))];
    const jobs=urls.map(url=>{
      if(!loaded.has(url)){const promise=new Promise(finish=>queue.push({url,finish}));loaded.set(url,promise);}
      return loaded.get(url);
    });
    drain();return Promise.all(jobs);
  }
  // Una imagen fallida puede recuperarse al volver la conexión.
  window.addEventListener?.('online',()=>{for(const [url,promise] of loaded)void promise.then(ok=>{if(!ok)loaded.delete(url);});});
  window.DulzorImages=Object.freeze({example,resolve,hasOwn,isBundled,preload});
})();
