'use strict';
const $=id=>document.getElementById(id);
const query=$('query'), suggestions=$('suggestions'), status=$('status'), clear=$('clear'), routeButton=$('route');
const map=L.map('map',{preferCanvas:true}).setView([49.116,-1.09],11);
const osm=L.tileLayer('https://tile.openstreetmap.org/{z}/{x}/{y}.png',{maxNativeZoom:19,maxZoom:20,keepBuffer:1,attribution:'© <a href="https://www.openstreetmap.org/copyright">OpenStreetMap contributors</a>'});
const ortho=L.tileLayer('https://data.geopf.fr/wmts?SERVICE=WMTS&VERSION=1.0.0&REQUEST=GetTile&LAYER=ORTHOIMAGERY.ORTHOPHOTOS&STYLE=normal&TILEMATRIXSET=PM&FORMAT=image/jpeg&TILEMATRIX={z}&TILECOL={x}&TILEROW={y}',{maxNativeZoom:19,maxZoom:20,keepBuffer:1,attribution:'© IGN – BD ORTHO® – Licence ouverte Etalab 2.0'});
let base=osm.addTo(map);
$('basemap').addEventListener('change',()=>{map.removeLayer(base);base=($('basemap').value==='ortho'?ortho:osm).addTo(map);});
const labels=L.layerGroup().addTo(map);let enabled=true,banTimer,banAbort,banId=0,fallback,cache=new Map();
// Les toponymes BAN comprennent notamment les voies sans numéro.
const topoCache=new Map();
let topoDecoder,topoRows=[],addressRows=[],topoAbort;
function decoder(){return topoDecoder??=Promise.all([
  import('https://cdn.jsdelivr.net/npm/@mapbox/vector-tile@2.0.4/+esm'),
  import('https://cdn.jsdelivr.net/npm/pbf@4.0.1/+esm')
]).catch(e=>{topoDecoder=null;throw e;});}
function topoTiles(b){
  const z=Math.min(14,map.getZoom()), n=2**z;
  const x=lon=>Math.floor((lon+180)/360*n), y=lat=>Math.floor((1-Math.asinh(Math.tan(lat*Math.PI/180))/Math.PI)/2*n);
  const tiles=[];
  for(let i=x(b.getWest());i<=x(b.getEast());i++)for(let j=y(b.getNorth());j<=y(b.getSouth());j++)if(i>=0&&i<n&&j>=0&&j<n)tiles.push([z,i,j]);
  return tiles.length<=32?tiles:[];
}
async function loadTopoTile(z,x,y,signal){
  const key=z+'/'+x+'/'+y,hit=topoCache.get(key);
  if(hit&&Date.now()-hit.time<120000)return hit.rows;
  const [{VectorTile},{default:Pbf}]=await decoder();
  const response=await fetch('https://plateforme.adresse.data.gouv.fr/tiles/ban/'+key+'.pbf',{signal});
  if(!response.ok)throw Error('Toponymes BAN');
  const tile=new VectorTile(new Pbf(new Uint8Array(await response.arrayBuffer())));
  const layer=tile.layers.toponymes,rows=[];
  for(let i=0;layer&&i<layer.length;i++){
    const f=layer.feature(i),p=f.properties;
    if(!/^50/.test(String(p.codeCommune||''))||!p.nomVoie)continue;
    // Le flux distingue les voies sans adresse par le nombre de numéros.
    if(!(p.nbNumeros==null||Number(p.nbNumeros)===0||p.type==='lieu-dit'||p.type==='lieudit'))continue;
    const g=f.toGeoJSON(x,y,z).geometry,c=g?.coordinates;
    if(g?.type!=='Point'||!Number.isFinite(c[0])||!Number.isFinite(c[1]))continue;
    rows.push([c[1],c[0],p.nomVoie,p.id||p.codeCommune+'|'+p.nomVoie]);
  }
  if(topoCache.size>=96)topoCache.delete(topoCache.keys().next().value);
  topoCache.set(key,{time:Date.now(),rows});
  return rows;
}
function renderMerged(){renderLabels([...topoRows,...addressRows]);}
async function loadToponymes(id){
  const b=map.getBounds().pad(.1),tiles=topoTiles(b);
  if(!tiles.length)return;
  const controller=new AbortController();topoAbort=controller;
  const t=setTimeout(()=>controller.abort(),7000);
  try{
    const rows=[],seen=new Set();
    // Limiter les appels simultanés et garder les résultats des tuiles disponibles.
    for(let i=0;i<tiles.length&&!controller.signal.aborted;i+=4){
      const results=await Promise.allSettled(tiles.slice(i,i+4).map(([z,x,y])=>loadTopoTile(z,x,y,controller.signal)));
      for(const r of results)if(r.status==='fulfilled')for(const row of r.value){
        if(!b.contains([row[0],row[1]])||seen.has(row[3]))continue;
        seen.add(row[3]);rows.push(row);
      }
    }
    if(id===banId&&enabled){topoRows=rows;renderMerged();}
  }finally{clearTimeout(t);}
}
function scheduleBan(){clearTimeout(banTimer);banAbort?.abort();topoAbort?.abort();topoRows=[];addressRows=[];const id=++banId;if(!enabled||map.getZoom()<13){labels.clearLayers();return;}banTimer=setTimeout(()=>{loadBan(id);loadToponymes(id).catch(()=>{});},450);}
function renderLabels(rows){labels.clearLayers();const occupied=new Set();for(const [lat,lon,name] of rows){const p=map.latLngToContainerPoint([lat,lon]);const key=Math.floor(p.x/125)+':'+Math.floor(p.y/25);if(occupied.has(key))continue;occupied.add(key);const el=document.createElement('span');el.textContent=name;L.marker([lat,lon],{icon:L.divIcon({className:'ban-label',html:el,iconSize:null}),interactive:false,keyboard:false}).addTo(labels);}}
async function loadBan(id){const b=map.getBounds().pad(.1),box=[b.getWest(),b.getSouth(),b.getEast(),b.getNorth()];const key=box.map(v=>v.toFixed(4)).join(',');const cached=cache.get(key);if(cached&&Date.now()-cached.time<120000){addressRows=cached.rows;renderMerged();return;}const controller=new AbortController();banAbort=controller;const timeout=setTimeout(()=>controller.abort(),8000);let rows=[];try{const p=new URLSearchParams({SERVICE:'WFS',VERSION:'2.0.0',REQUEST:'GetFeature',TYPENAMES:'BAN.DATA.GOUV:ban',SRSNAME:'CRS:84',BBOX:box.join(',')+',CRS:84',COUNT:'1500',OUTPUTFORMAT:'application/json'});const r=await fetch('https://data.geopf.fr/wfs/ows?'+p,{signal:controller.signal});if(!r.ok)throw Error('BAN');const data=await r.json();const seen=new Set();for(const f of data.features||[]){const p=f.properties||{},c=f.geometry?.coordinates,n=p.nom_voie||p.voie||p.nomVoie||p.nom_voie_lieu_dit;if(!n||!Array.isArray(c)||!Number.isFinite(c[0])||!Number.isFinite(c[1]))continue;const k=n+'|'+Math.round(c[1]*300)+'|'+Math.round(c[0]*300);if(seen.has(k))continue;seen.add(k);rows.push([c[1],c[0],n]);if(rows.length>=110)break;}if(!rows.length)throw Error('No labels');if(cache.size>=24)cache.delete(cache.keys().next().value);cache.set(key,{time:Date.now(),rows});}catch(e){if(id!==banId)return;try{fallback??=fetch('assets/ban_manche.json').then(r=>{if(!r.ok)throw Error('fallback');return r.json();});const data=await fallback;rows=data.labels.filter(x=>b.contains([x[0],x[1]])).slice(0,110);}catch(e){fallback=null;}}finally{clearTimeout(timeout);}if(id===banId&&enabled){addressRows=rows;renderMerged();}}
map.on('movestart zoomstart',()=>{clearTimeout(banTimer);banAbort?.abort();topoAbort?.abort();++banId;});map.on('moveend zoomend',scheduleBan);$('ban').onclick=()=>{enabled=!enabled;$('ban').setAttribute('aria-pressed',String(enabled));$('ban').textContent=enabled?'Voies BAN ✓':'Voies BAN';scheduleBan();};
let searchTimer,searchAbort,searchId=0,selected,position,pin,positionPin,line,routeAbort;
function hideSuggestions(){suggestions.replaceChildren();suggestions.hidden=true;query.setAttribute('aria-expanded','false');}
function stopSearch(){clearTimeout(searchTimer);searchAbort?.abort();return ++searchId;}
function stopRoute(){routeAbort?.abort();if(line){line.remove();line=null;}routeButton.disabled=false;}
function select(f){stopSearch();stopRoute();hideSuggestions();const c=f.geometry.coordinates;selected=L.latLng(c[1],c[0]);query.value=f.properties.label;clear.hidden=false;if(pin)pin.remove();pin=L.circleMarker(selected,{radius:9,color:'white',weight:2,fillColor:'#e53935',fillOpacity:1}).addTo(map);status.textContent=query.value;routeButton.hidden=false;map.setView(selected,16);}
async function search(value,id,submit=false){const controller=new AbortController();searchAbort=controller;const timeout=setTimeout(()=>controller.abort(),6000);try{const words=value.split(/\s+/).length,limit=submit?5:words<=1?12:words<=3?8:5;const params=new URLSearchParams({q:value,index:'address',depcode:'50',autocomplete:'1',limit:String(limit)});const r=await fetch('https://data.geopf.fr/geocodage/search?'+params,{signal:controller.signal});if(!r.ok)throw Error();const data=await r.json();if(id!==searchId)return;const seen=new Set();const results=(data.features||[]).filter(f=>{const p=f.properties||{},label=p.label;if(!label||seen.has(label.toLowerCase())||!(/^50/.test(p.citycode||'')||/^50/.test(p.postcode||'')))return false;seen.add(label.toLowerCase());return true;}).slice(0,limit);if(submit&&results.length){select(results[0]);return;}hideSuggestions();if(!results.length){status.textContent='Aucune adresse correspondante.';return;}for(const f of results){const btn=document.createElement('button');btn.type='button';btn.textContent=f.properties.label;btn.onclick=()=>select(f);suggestions.append(btn);}suggestions.hidden=false;query.setAttribute('aria-expanded','true');status.textContent='Sélectionnez une adresse.';}catch(e){if(id===searchId)status.textContent='Recherche indisponible. Réessayez.';}finally{clearTimeout(timeout);}}
query.addEventListener('input',()=>{const id=stopSearch(),value=query.value.trim();clear.hidden=!query.value;hideSuggestions();if(value.length>=2){status.textContent='Recherche…';searchTimer=setTimeout(()=>search(value,id),150);}else status.textContent='Recherchez une adresse dans la Manche.';});
$('form').onsubmit=e=>{e.preventDefault();const value=query.value.trim();if(value){const id=stopSearch();hideSuggestions();search(value,id,true);}};
clear.onclick=()=>{stopSearch();stopRoute();query.value='';clear.hidden=true;hideSuggestions();selected=null;pin?.remove();pin=null;routeButton.hidden=true;status.textContent='Recherchez une adresse dans la Manche.';query.focus();};
query.addEventListener('keydown',e=>{if(e.key==='Escape'){stopSearch();hideSuggestions();}if(e.key==='ArrowDown'&&!suggestions.hidden){e.preventDefault();suggestions.querySelector('button')?.focus();}});
$('locate').onclick=()=>{if(!navigator.geolocation){status.textContent='Localisation indisponible.';return;}status.textContent='Localisation en cours…';navigator.geolocation.getCurrentPosition(p=>{position=L.latLng(p.coords.latitude,p.coords.longitude);positionPin?.remove();positionPin=L.circleMarker(position,{radius:8,color:'white',fillColor:'#1976d2',fillOpacity:1}).addTo(map);map.setView(position,15);status.textContent='Position GPS : précision estimée ±'+Math.round(p.coords.accuracy)+' m.';},()=>status.textContent='Impossible de lire la position GPS.',{enableHighAccuracy:true,timeout:15000,maximumAge:0});};
routeButton.onclick=async()=>{if(!selected||!position){status.textContent='Localisez-vous avant de calculer le trajet.';return;}stopRoute();const c=new AbortController();routeAbort=c;routeButton.disabled=true;const t=setTimeout(()=>c.abort(),20000);try{const r=await fetch('https://router.project-osrm.org/route/v1/driving/'+position.lng+','+position.lat+';'+selected.lng+','+selected.lat+'?overview=full&geometries=geojson&steps=false',{signal:c.signal});if(!r.ok)throw Error();const d=await r.json();if(c!==routeAbort||c.signal.aborted)return;const a=d.routes[0];line=L.geoJSON(a.geometry,{style:{color:'#1976d2',weight:5}}).addTo(map);map.fitBounds(line.getBounds(),{padding:[36,36]});status.textContent='Trajet estimé : '+(a.distance/1000).toFixed(1)+' km, environ '+Math.round(a.duration/60)+' min. Sans guidage.';}catch(e){if(c===routeAbort&&!c.signal.aborted)status.textContent='Itinéraire indisponible.';}finally{clearTimeout(t);if(c===routeAbort)routeButton.disabled=false;}};
