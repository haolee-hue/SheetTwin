'use strict';

const MAIN = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const REL = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const PKG = 'http://schemas.openxmlformats.org/package/2006/relationships';
const DRAW = 'http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing';
const DRAWMAIN = 'http://schemas.openxmlformats.org/drawingml/2006/main';
const TYPES = 'http://schemas.openxmlformats.org/package/2006/content-types';
const HDR = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
const EDGES = ['left','right','top','bottom'];
const WEIGHTS = ['hair','thin','medium','thick','double','dashed','dotted'];
const MAX_CELLS = 7200;

function normalizeGrid(raw) {
  function axis(a, max, label) {
    if (!Array.isArray(a) || !a.length || a.length > max ||
        a.some(x => !Number.isFinite(x) || x <= 0 || x > 4000)) {
      throw Error('Invalid ' + label + ' dimensions.');
    }
    return a;
  }
  function hex(x, fallback) {
    return typeof x === 'string' && /^#?[0-9a-f]{6}$/i.test(x)
      ? x.replace('#','').toUpperCase() : fallback;
  }
  if (!raw || typeof raw !== 'object') throw Error('No table was returned.');
  const rows = axis(raw.rows,120,'row'), cols = axis(raw.cols,60,'column');
  if (rows.length * cols.length > MAX_CELLS || !Array.isArray(raw.cells) ||
      raw.cells.length > rows.length * cols.length || !raw.cells.length) throw Error('The table is empty or too large.');
  const seen = new Set();
  const cells = raw.cells.map(x => {
    if (!x || !Number.isInteger(x.r) || !Number.isInteger(x.c)) throw Error('A cell has an invalid position.');
    const rs = x.rs ?? 1, cs = x.cs ?? 1;
    if (![rs,cs].every(n => Number.isInteger(n) && n >= 1) ||
        x.r < 0 || x.c < 0 || x.r+rs > rows.length || x.c+cs > cols.length) throw Error('A cell is outside the grid.');
    for (let r=x.r;r<x.r+rs;r++) for (let c=x.c;c<x.c+cs;c++) {
      const id=r*cols.length+c;
      if (seen.has(id)) throw Error('Overlapping cells or merges. Try a tighter scan.');
      seen.add(id);
    }
    if (x.text != null && typeof x.text !== 'string') throw Error('A cell is not text.');
    const borders = {};
    for (const edge of EDGES) {
      const val=x.borders && x.borders[edge];
      borders[edge] = WEIGHTS.includes(val) ? val : '';
    }
    return {r:x.r,c:x.c,rs,cs,text:(x.text||'').slice(0,32767),
      fill:hex(x.fill,''), ink:hex(x.ink,'000000'), borderColor:hex(x.borderColor,'000000'), borders,
      size:Number.isFinite(x.size)?Math.max(6,Math.min(44,x.size)):11,
      bold:x.bold===true, italic:x.italic===true,
      align:['left','center','right'].includes(x.align)?x.align:'left',
      valign:['top','center','bottom'].includes(x.valign)?x.valign:'center',
      wrap:x.wrap!==false};
  });
  return {rows,cols,cells};
}

function escapeXML(s) {
  const cleaned=Array.from(String(s)).filter(ch=>{
    const n=ch.codePointAt(0);
    return n===9||n===10||n===13||(n>=32&&n<=0xd7ff)||(n>=0xe000&&n<=0xfffd)||n>=0x10000;
  }).join('');
  return cleaned.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;')
    .replace(/"/g,'&quot;').replace(/'/g,'&apos;');
}

function column(n) {
  let c='';
  for(n++;n>0;n=Math.floor((n-1)/26)) c=String.fromCharCode(65+(n-1)%26)+c;
  return c;
}
function address(r,c) { return column(c)+(r+1); }

function utf8(s) {
  const a=[];
  for (const ch of s) {
    const n=ch.codePointAt(0);
    if(n<128) a.push(n);
    else if(n<2048) a.push(192|(n>>6),128|(n&63));
    else if(n<65536) a.push(224|(n>>12),128|((n>>6)&63),128|(n&63));
    else a.push(240|(n>>18),128|((n>>12)&63),128|((n>>6)&63),128|(n&63));
  }
  return Uint8Array.from(a);
}

function fromB64(s) {
  const bytes=new Uint8Array(Math.floor(s.length*3/4));
  let acc=0,bits=0,idx=0;
  for(const ch of s) {
    if(ch==='=') break;
    const val=B64.indexOf(ch);
    if(val<0) continue;
    acc=(acc<<6)|val;
    bits+=6;
    if(bits>=8) { bits-=8; bytes[idx++]=(acc>>bits)&255; }
  }
  return bytes.subarray(0,idx);
}

function toB64(a) {
  const chunks=[];
  let s='';
  for(let i=0;i<a.length;i+=3) {
    const n=(a[i]<<16)|((a[i+1]||0)<<8)|(a[i+2]||0);
    s+=B64[n>>18]+B64[(n>>12)&63]+(i+1<a.length?B64[(n>>6)&63]:'=')+(i+2<a.length?B64[n&63]:'=');
    if(s.length>=8192){chunks.push(s);s='';}
  }
  chunks.push(s);
  return chunks.join('');
}

const CRC=Array.from({length:256},(_,n)=>{
  for(let k=0;k<8;k++) n=(n&1?0xedb88320:0)^(n>>>1);
  return n;
});
function crc32(bytes) {
  let c=0xffffffff;
  for(const b of bytes) c=CRC[(c^b)&255]^(c>>>8);
  return (c^0xffffffff)>>>0;
}

function zipStore(entries) {
  const files=[], directory=[];
  let offset=0, centralSize=0;
  for(const [path,content] of entries) {
    const name=utf8(path), data=typeof content==='string'?utf8(content):content, crc=crc32(data);
    const local=new Uint8Array(30+name.length), l=new DataView(local.buffer);
    const u=(p,v)=>l.setUint16(p,v,true), d=(p,v)=>l.setUint32(p,v,true);
    d(0,0x04034b50); u(4,20); u(6,0x800); u(12,0x21); d(14,crc);
    d(18,data.length); d(22,data.length); u(26,name.length); local.set(name,30);
    const central=new Uint8Array(46+name.length), c=new DataView(central.buffer);
    const U=(p,v)=>c.setUint16(p,v,true), D=(p,v)=>c.setUint32(p,v,true);
    D(0,0x02014b50);U(4,20);U(6,20);U(8,0x800);U(14,0x21);D(16,crc);
    D(20,data.length);D(24,data.length);U(28,name.length);D(42,offset);central.set(name,46);
    files.push(local,data);directory.push(central);
    offset+=local.length+data.length;
    centralSize+=central.length;
  }
  const end=new Uint8Array(22),e=new DataView(end.buffer);
  e.setUint32(0,0x06054b50,true); e.setUint16(8,entries.length,true);e.setUint16(10,entries.length,true);
  e.setUint32(12,centralSize,true);e.setUint32(16,offset,true);
  const all=new Uint8Array(offset+centralSize+22);
  let n=0;
  for(const a of [...files,...directory,end]) { all.set(a,n); n+=a.length; }
  return all;
}

function buildWorkbook(gridJSON, imageB64, imageWidth, imageHeight) {
  const g=normalizeGrid(JSON.parse(gridJSON));
  const img=fromB64(imageB64);
  if(img.length<4||img[0]!==255||img[1]!==216||!(imageWidth>0)||!(imageHeight>0)) throw Error('No usable source photo.');
  const fonts=['<font><sz val="11"/><color rgb="FF000000"/><name val="Arial"/><family val="2"/></font>'];
  const fills=['<fill><patternFill patternType="none"/></fill>','<fill><patternFill patternType="gray125"/></fill>'];
  const borders=['<border><left/><right/><top/><bottom/><diagonal/></border>'];
  const xfs=['<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'];
  const cache=[new Map(),new Map(),new Map(),new Map()];
  function index(group, xml) {
    const lists=[fonts,fills,borders,xfs], m=cache[group];
    if(!m.has(xml)) { m.set(xml,lists[group].length); lists[group].push(xml); }
    return m.get(xml);
  }
  function styling(x, mask) {
    const fid=index(0,'<font>'+(x.bold?'<b/>':'')+(x.italic?'<i/>':'')+
      '<sz val="'+x.size+'"/><color rgb="FF'+x.ink+'"/><name val="Arial"/><family val="2"/></font>');
    const fill=x.fill?index(1,'<fill><patternFill patternType="solid"><fgColor rgb="FF'+x.fill+
      '"/><bgColor indexed="64"/></patternFill></fill>'):0;
    const enabled=EDGES.map((side,i)=>mask[i]&&x.borders[side]?x.borders[side]:'');
    const border=enabled.some(Boolean)?index(2,'<border>'+EDGES.map((side,i)=>enabled[i]
      ?'<'+side+' style="'+enabled[i]+'"><color rgb="FF'+x.borderColor+'"/></'+side+'>'
      :'<'+side+'/>').join('')+'<diagonal/></border>'):0;
    return index(3,'<xf numFmtId="0" fontId="'+fid+'" fillId="'+fill+'" borderId="'+border+
      '" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1"><alignment horizontal="'+
      x.align+'" vertical="'+x.valign+'" wrapText="'+(x.wrap?'1':'0')+'"/></xf>');
  }
  const buckets=g.rows.map(()=>[]), merges=[];
  for(const x of g.cells) {
    if(x.rs>1||x.cs>1) merges.push(address(x.r,x.c)+':'+address(x.r+x.rs-1,x.c+x.cs-1));
    for(let r=x.r;r<x.r+x.rs;r++) for(let c=x.c;c<x.c+x.cs;c++) {
      const anchor = r===x.r&&c===x.c;
      const mask=anchor?[true,true,true,true]:[c===x.c,c===x.c+x.cs-1,r===x.r,r===x.r+x.rs-1];
      const style=styling(x,mask), tag='<c r="'+address(r,c)+'" s="'+style+'"';
      buckets[r].push([c,anchor&&x.text ? tag+' t="inlineStr"><is><t xml:space="preserve">'+escapeXML(x.text)+'</t></is></c>' : tag+'/>']);
    }
  }
  const cols=g.cols.map((px,i)=>{
    const width=Math.max(0.6,Math.min(255,(px-5)/7)).toFixed(3);
    return '<col min="'+(i+1)+'" max="'+(i+1)+'" width="'+width+'" customWidth="1"/>';
  }).join('');
  const data=buckets.map((items,i)=>'<row r="'+(i+1)+'" ht="'+Math.max(3,Math.min(405,g.rows[i]*0.75)).toFixed(2)+
    '" customHeight="1">'+items.sort((a,b)=>a[0]-b[0]).map(a=>a[1]).join('')+'</row>').join('');
  const views='<sheetViews><sheetView workbookViewId="0" showGridLines="0"/></sheetViews>';
  const prefix='<worksheet xmlns="'+MAIN+'" xmlns:r="'+REL+'">';
  const margins='<pageMargins left="0.25" right="0.25" top="0.35" bottom="0.35" header="0.1" footer="0.1"/>';
  const sheet1=prefix+'<dimension ref="A1:'+address(g.rows.length-1,g.cols.length-1)+'"/>'+views+
    '<sheetFormatPr defaultRowHeight="15"/><cols>'+cols+'</cols><sheetData>'+data+'</sheetData>'+
    (merges.length?'<mergeCells count="'+merges.length+'">'+merges.map(v=>'<mergeCell ref="'+v+'"/>').join('')+'</mergeCells>':'')+
    margins+'</worksheet>';
  const sheet2=prefix+views+'<sheetData/>'+margins+'<drawing r:id="rId1"/></worksheet>';
  const workbook='<workbook xmlns="'+MAIN+'" xmlns:r="'+REL+'"><bookViews><workbookView/></bookViews><sheets>'+
    '<sheet name="Editable" sheetId="1" r:id="rId1"/><sheet name="Scan" sheetId="2" r:id="rId2"/></sheets></workbook>';
  const stylelist=(k,a)=>'<'+k+' count="'+a.length+'">'+a.join('')+'</'+k+'>';
  const styles='<styleSheet xmlns="'+MAIN+'">'+stylelist('fonts',fonts)+stylelist('fills',fills)+
    stylelist('borders',borders)+'<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'+
    stylelist('cellXfs',xfs)+'<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>';
  const scale=Math.min(1,1150/Math.max(imageWidth,imageHeight)), cx=Math.round(imageWidth*scale*9525), cy=Math.round(imageHeight*scale*9525);
  const drawing='<xdr:wsDr xmlns:xdr="'+DRAW+'" xmlns:a="'+DRAWMAIN+'" xmlns:r="'+REL+'"><xdr:oneCellAnchor>'+
    '<xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'+
    '<xdr:ext cx="'+cx+'" cy="'+cy+'"/><xdr:pic><xdr:nvPicPr><xdr:cNvPr id="1" name="Source scan"/><xdr:cNvPicPr/></xdr:nvPicPr>'+
    '<xdr:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>'+
    '<xdr:spPr><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/></xdr:oneCellAnchor></xdr:wsDr>';
  const relationships=entries=>'<Relationships xmlns="'+PKG+'">'+entries.map(([i,type,target])=>
    '<Relationship Id="rId'+i+'" Type="'+REL+'/'+type+'" Target="'+target+'"/>').join('')+'</Relationships>';
  const ct='<Types xmlns="'+TYPES+'"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'+
    '<Default Extension="xml" ContentType="application/xml"/><Default Extension="jpg" ContentType="image/jpeg"/>'+
    ['/xl/workbook.xml|spreadsheetml.sheet.main','/xl/styles.xml|spreadsheetml.styles','/xl/worksheets/sheet1.xml|spreadsheetml.worksheet',
     '/xl/worksheets/sheet2.xml|spreadsheetml.worksheet','/xl/drawings/drawing1.xml|drawing'].map(pair=>{
      const [p,t]=pair.split('|');return '<Override PartName="'+p+'" ContentType="application/vnd.openxmlformats-officedocument.'+t+'+xml"/>';
    }).join('')+'</Types>';
  const entries=[
    ['[Content_Types].xml',ct],['_rels/.rels',relationships([[1,'officeDocument','xl/workbook.xml']])],
    ['xl/workbook.xml',workbook],['xl/_rels/workbook.xml.rels',relationships([[1,'worksheet','worksheets/sheet1.xml'],
      [2,'worksheet','worksheets/sheet2.xml'],[3,'styles','styles.xml']])],
    ['xl/styles.xml',styles],['xl/worksheets/sheet1.xml',sheet1],['xl/worksheets/sheet2.xml',sheet2],
    ['xl/worksheets/_rels/sheet2.xml.rels',relationships([[1,'drawing','../drawings/drawing1.xml']])],
    ['xl/drawings/drawing1.xml',drawing],['xl/drawings/_rels/drawing1.xml.rels',relationships([[1,'image','../media/image1.jpg']])]
  ].map(([p,v])=>[p,HDR+v]);
  entries.push(['xl/media/image1.jpg',img]);
  return toB64(zipStore(entries));
}

function gridForPreview(json) { return JSON.stringify(normalizeGrid(JSON.parse(json))); }

if (typeof module !== 'undefined') module.exports={buildWorkbook,normalizeGrid};
