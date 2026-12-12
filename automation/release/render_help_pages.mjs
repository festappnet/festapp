import {execFileSync} from 'node:child_process';
import {readConfig} from './organizers/context.mjs';
import {documentLocales, localizedAssets, publicAlternates, publicDocumentLinks, publicLanguageSwitch, publicLanguageUrl, readPublicProfiles} from './organizers/public_languages.mjs';
import writeIfChanged from '../lib/write_if_changed.cjs';
import {publicRuntime} from './organizers/public_runtime.mjs';
import { helpActionWebPath, publicHelpRoot } from '../../web_client/src/services/help_action_routes.js';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
import {articleSections} from './help/search_index.mjs';
import {readMcpReference,renderMcpReference,renderMcpPrompts} from './help/mcp_reference.mjs';
import {renderSiteShell, publicThemeHead, publicThemeBody} from './organizers/site_shell.mjs';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const arg = name => {const i = process.argv.indexOf(name); return i < 0 ? null : process.argv[i + 1];};
const configPath = path.resolve(arg('--config') || path.join(root, 'automation/project.conf'));
const config = readConfig(configPath);
const value = key => config[key] ?? '';
const profiles = readPublicProfiles();
const primary = profiles[value('WEB_ORGANIZER_CONTENT_PROFILE')];
const configuredLocale = value('WEB_SUPPORTED_LANGUAGES').split(',')[0]?.trim() || 'cs';
const locale = arg('--locale') || configuredLocale;
const preview = process.argv.includes('--preview');
const locales = documentLocales(config, profiles).filter((language, index) => index === 0 || profiles[primary?.translations?.[language]]?.help);
const localized = process.argv.includes('--localized') && locales.length > 1;
const translated = localized && locales.slice(1).includes(locale);
const selected = translated ? profiles[primary.translations[locale]]
  : preview && locale !== configuredLocale ? Object.values(profiles).find(profile => profile.locale === locale && profile.help)
  : primary;
const enabled = value('WEB_ORGANIZER_LANDING_ENABLED') === 'true' && Boolean(primary?.help);
if (process.argv.includes('--published-language')) {
  process.stdout.write(enabled && ['cs', 'en'].includes(configuredLocale) ? configuredLocale : '');
  process.exit(0);
}
const outputRoot = path.resolve(arg('--output-root') || path.join(root, 'web_client/public'));
if (!enabled) {
  if (arg('--output')) fs.rmSync(path.resolve(arg('--output')), {recursive:true, force:true});
  else for (const language of ['cs','en']) fs.rmSync(path.join(outputRoot, publicHelpRoot(language).slice(1,-1)), {recursive:true, force:true});
  console.log('Public help disabled for this tenant.');
  process.exit(0);
}
if (!['cs', 'en', ...locales].includes(locale)) throw new Error('Unknown help locale');
if (!preview && locale !== configuredLocale && !translated) throw new Error('Help locale differs from the selected tenant');
// Authored help is versioned; the single local output is disposable build input.
const helpRoot = publicHelpRoot(translated ? configuredLocale : locale);
const assetRoot = helpRoot + (translated ? `assets/${locale}/` : 'assets/');
const destination = path.resolve(arg('--output') || path.join(outputRoot, translated ? path.join(localizedAssets.slice(1), locale) : '', helpRoot.slice(1,-1)));
// A tenant switch cannot ship stale guides from another locale.
if (!translated && !arg('--output')) for (const other of ['cs','en'].map(publicHelpRoot).filter(path=>path!==helpRoot)) fs.rmSync(path.join(outputRoot,other.slice(1,-1)),{recursive:true,force:true});
let target = destination;
if (path.basename(target) !== helpRoot.slice(1,-1)) throw new Error('Help output must match the selected locale directory');
target = fs.mkdtempSync(path.join(os.tmpdir(), 'festapp-help-'));
process.on('exit', () => fs.rmSync(target,{recursive:true,force:true}));
const directory = path.join(root, 'automation/release/help');
const source = path.join(directory, selected.help.source);
const readPages = profile => JSON.parse(fs.readFileSync(path.join(directory, profile.help.pages), 'utf8'));
const pages = readPages(selected);
if (translated) {
  const identity = rows => rows.map(({id, slug, category}) => ({id, slug, category}));
  if (JSON.stringify(identity(pages)) !== JSON.stringify(identity(readPages(primary)))) {
    throw new Error('Translated help must cover the default help routes in the same order');
  }
}
const ui = selected.help.ui
  ? JSON.parse(fs.readFileSync(path.join(directory, selected.help.ui), 'utf8'))
  : JSON.parse(fs.readFileSync(path.join(directory, 'ui.json'), 'utf8'))[locale];
const site = JSON.parse(fs.readFileSync(path.join(root, 'automation/release/organizers', selected.content), 'utf8')).publicProjection;
const brand = locale !== 'en' ? (value('APP_NAME') || 'vstupenky.online') : 'Festapp Tickets';
const origin = new URL(value('WEB_LINK')).origin;
// Shared authored endpoint metadata also serves builds without generated API files.
const apiEndpoint = selected.help.apiEndpoint;
const apiFacade = JSON.parse(fs.readFileSync(path.join(root,'packages/festapp_contracts/api-facades.json'),'utf8'))
  .find(endpoint => endpoint.endpointId === apiEndpoint);
if (!apiFacade) throw new Error('Missing canonical API facade');
const apiBase = new URL('proofs/dpop/',apiFacade.publicBase+'/');
const apiReferenceUrl = new URL('docs/',apiBase).href;
const apiSchemaUrl = new URL('openapi.json',apiBase).href;


const escape = text => String(text).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const socialImage = new URL(site.seo.image, origin).href;
const socialMeta = `<meta property="og:locale" content="${escape(site.ogLocale)}"><meta property="og:image" content="${escape(socialImage)}"><meta property="og:image:width" content="${Number(site.seo.imageWidth ?? 1200)}"><meta property="og:image:height" content="${Number(site.seo.imageHeight ?? 630)}"><meta property="og:image:alt" content="${escape(site.seo.imageAlt)}"><meta name="twitter:card" content="summary_large_image"><meta name="twitter:image" content="${escape(socialImage)}"><meta name="twitter:image:alt" content="${escape(site.seo.imageAlt)}">`;
const digest = data => createHash('sha256').update(data).digest('hex').slice(0,12);
const read = file => fs.readFileSync(path.join(directory,file), 'utf8');
const runtime=publicRuntime(root,{builtIndex:arg('--built-index'),entry:'src/marketing/help.js',assetRoot});
const assets = {...runtime.assets};
// Ship the runnable source directly so the guide cannot retain a stale copy.
if (pages.some(page => page.id === 'webhooks')) {
  assets['webhook-receiver.mjs'] = fs.readFileSync(path.join(root,'tools/festapp/examples/webhook-receiver.mjs'));
}
if(preview && locale==='en')for(const[name,source]of Object.entries({
 'brand-logo.svg':'header-dark','brand-logo-light.svg':'header',
 'brand-symbol.svg':'symbol-dark','brand-wordmark.svg':'wordmark-dark','brand-wordmark-stacked.svg':'wordmark-dark',
}))assets[name]=fs.readFileSync(path.join(root,'assets/brand/festapp-tickets','festapp-tickets-'+source+'.svg'));

const measurementPreset = fs.readFileSync(path.join(root,'integrations/measurement/festapp-host-gtm.json'));
const measurementPresetName = `festapp-host-gtm.${digest(measurementPreset)}.json`;
assets[measurementPresetName] = measurementPreset;
const measurementPresetUrl = assetRoot + measurementPresetName;
const hasMcpGuides=pages.some(page=>['ai-agents','mcp-reference'].includes(page.id));
const mcpReference = hasMcpGuides ? readMcpReference(root) : null;
const mcpPrompts = JSON.parse(read('mcp-prompts.json'));
if(hasMcpGuides)assets['mcp-reference.json'] = JSON.stringify(mcpReference,null,2)+'\n';
const wordpressPublished = JSON.parse(read('download.json')).directoryStatus === 'published';
const helpCategories = profile => JSON.parse(read(profile.help.categories ?? 'categories.json'))
  .map(category => ({...(profile.help.categories ? category : category[profile.locale]), category:category.id}));
const categories = helpCategories(selected);
if (translated) {
  const routes = rows => rows.map(({category, slug}) => ({category, slug}));
  if (JSON.stringify(routes(categories)) !== JSON.stringify(routes(helpCategories(primary)))) {
    throw new Error('Translated help must cover the default category routes in the same order');
  }
}
const usedMediaIds = new Set([
 ...pages.flatMap(page=>[page.preview,...[...fs.readFileSync(path.join(source,(page.slug||'index')+'.html'),'utf8').matchAll(/\{\{(?:MEDIA|PREVIEW):([a-z0-9/-]+)\}\}/g)].map(match=>match[1])]),
 ...categories.map(category => category.preview),
].filter(Boolean));
const media = JSON.parse(read('media.json')).filter(item => item.locale === locale && usedMediaIds.has(item.id) && (locale !== 'en' || !/^en\/(?:wordpress|joomla|wix)\//.test(item.id)) && (wordpressPublished || !/\/wordpress\/(?:01-get-started|02-block-editor)$/.test(item.id)));
const mediaWorkflows = new Map(media.map(item => [item.id,item.workflow]));
const previewImages = new Map();
const figures = new Map(media.map(item => {
  if (!/^[a-z0-9/-]+$/.test(item.id)) throw new Error('Invalid help media identity');
  const relative = item.sourceAsset || item.file;
  const valid = item.sourceAsset ? /^web\/organizers-media\/(?:en\/)?[a-z0-9-]+\.(?:png|jpg|webp)$/ : /^[a-z0-9/-]+\.(?:png|jpg|webp)$/;
  if (!valid.test(relative)) throw new Error('Invalid help media path');
  const data = fs.readFileSync(path.join(item.sourceAsset ? root : path.join(directory,'media'),relative));
  if (!preview && locale==='en' && (!item.sha256 || !item.reviewedAt)) throw new Error(`English help screenshot has not been reviewed: ${item.id}`);
  if (item.sha256 && createHash('sha256').update(data).digest('hex') !== item.sha256) throw new Error(`Help screenshot requires review: ${item.id}`);
  const name = `${item.id.replaceAll('/','-')}.${digest(data)}${path.extname(relative)}`;
  assets[name] = data;
  const href = `${assetRoot}${name}`;
  const previewContent = `<img src="${href}" width="${item.width}" height="${item.height}" alt="" loading="lazy" decoding="async">`;
  previewImages.set(item.id, `<span class="guide-preview${item.device === 'mobile' ? ' guide-preview-mobile' : ''}${['detail','upper'].includes(item.previewCrop) ? ' guide-preview-'+item.previewCrop : ''}">${item.device === 'mobile' ? `<span class="guide-device">${previewContent}</span>` : previewContent}</span>`);
  return [item.id, `<figure class="guide-screenshot${item.device === 'mobile' ? ' guide-screenshot-mobile' : ''}"><a href="${href}" target="_blank" rel="noopener" aria-label="${escape(item.openLabel)}"><img src="${href}" width="${item.width}" height="${item.height}" loading="lazy" alt="${escape(item.alt)}"></a><figcaption>${escape(item.caption)}</figcaption></figure>`];
}));
let fontFaces = '';
for (const [file,weight] of [['Futura PT Book.ttf',400],['Futura PT Medium.ttf',500]]) {
  const data = fs.readFileSync(path.join(root,'automation/fonts',file));
  const name = file.replaceAll(' ', '').replace('.ttf',`.${digest(data)}.ttf`); assets[name] = data;
  fontFaces += `@font-face{font-family:Futura;src:url("${name}") format("truetype");font-weight:${weight};font-style:normal;font-display:swap}\n`;
}
// A single style authority for the homepage and help shell, followed by reader-only rules.
const css = fontFaces + fs.readFileSync(path.join(root,'automation/release/organizers/page.css'),'utf8') + '\n' + read('help.css');
const cssName = `help.${digest(css)}.css`; assets[cssName] = css;
const script = read('help.js'); const jsName = `help.${digest(script)}.js`; assets[jsName] = script;
const generator = fs.readFileSync(path.join(source,'embed-generator.html'),'utf8');
const href = page => publicLanguageUrl(helpRoot + (page.slug ? page.slug + '/' : ''), locale, translated ? configuredLocale : locale);
const indexHref = publicLanguageUrl(helpRoot, locale, translated ? configuredLocale : locale);
const categoryPages = categories.map(category => ({...category, id:'category.'+category.category, label:ui.categories[category.category], collection:true}));
const categoryFor = page => categoryPages.find(category => category.category === page.category);
const allPages = [...pages, ...categoryPages];
if (new Set(allPages.map(page => page.slug)).size !== allPages.length) throw new Error('Duplicate help route');
const previewImage = id => {
  if (id === null || (translated && !id)) return '';
  if (!previewImages.has(id)) throw new Error(`Missing ${locale} guide preview: ${id}`);
  return previewImages.get(id);
};
const articleList = category => `<div class="guide-list">${pages.filter(p => p.category === category).map(page => `<a href="${href(page)}">${previewImage(page.preview)}<strong>${escape(page.title)}</strong><span>${escape(page.description)}</span></a>`).join('')}</div>`;
const navigation = current => `<ul><li><a href="${helpRoot}"${!current.slug ? ' aria-current="page"' : ''}>${escape(pages[0].label)}</a></li>${categoryPages.map(category => `<li><a href="${href(category)}"${current.id === category.id ? ' aria-current="page"' : ''}>${escape(category.label)}</a>${current.category === category.category ? `<ul class="help-nav-articles">${pages.filter(page => page.category === category.category).map(page => `<li><a href="${href(page)}"${page.id === current.id ? ' aria-current="page"' : ''}>${escape(page.label)}</a></li>`).join('')}</ul>` : ''}</li>`).join('')}</ul>`;
const guideDirectory = `<div class="help-category-directory">${categoryPages.map(category => `<section><h2><a href="${href(category)}">${previewImage(category.preview)}${escape(category.label)}</a></h2><p>${escape(category.description)}</p><a href="${href(category)}">${escape(ui.browseCategory)}</a></section>`).join('')}</div>`;
const appLink = intent => {
  const label = ui.appActions[intent];
  if (!label) throw new Error(`Unknown help action: ${intent}`);
  const url = helpActionWebPath(intent);
  if (!url) throw new Error(`Unknown help action: ${intent}`);
  return `<a class="help-step-action" href="${url}" target="_blank" rel="noopener" aria-label="${escape(label+' ('+ui.opensNewTab+')')}">${escape(label)}<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="M14 3h7v7M21 3 10 14M10 5H5a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-5"/></svg></a>`;
};
const searchIcon = '<svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><circle cx="10.5" cy="10.5" r="6.5"/><path d="m16 16 4.5 4.5"/></svg>';
const searchChrome = `<div class="help-toolbar"><div class="help-toolbar-inner"><a href="${helpRoot}" class="help-toolbar-home">${escape(ui.organizerHelp)}</a><button type="button" class="help-search-trigger" data-search-open aria-haspopup="dialog" aria-controls="help-search-dialog" hidden>${searchIcon}<span>${escape(ui.searchTrigger)}</span><kbd data-search-shortcut>Ctrl K</kbd></button></div></div><dialog id="help-search-dialog" class="help-search-dialog" aria-labelledby="help-search-title"><div class="help-search-top"><h2 id="help-search-title">${escape(ui.searchLabel)}</h2><button type="button" data-search-close aria-label="${escape(ui.searchClose)}"><svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><path d="m6 6 12 12M18 6 6 18"/></svg></button></div><form class="help-search" data-help-search role="search" action="${helpRoot}" method="get">${translated ? `<input type="hidden" name="lang" value="${locale}">` : ''}<div class="help-search-fields">${searchIcon}<input id="help-query" name="q" aria-label="${escape(ui.searchLabel)}" type="search" maxlength="200" placeholder="${escape(ui.searchPlaceholder)}" autocomplete="off" autofocus><button type="button" data-search-clear hidden>${escape(ui.searchClear)}</button></div><div class="help-search-options"><label for="help-category">${escape(ui.searchCategory)}</label><select id="help-category" name="category"><option value="">${escape(ui.searchAll)}</option>${categoryPages.map(category => `<option value="${category.category}">${escape(category.label)}</option>`).join('')}</select></div></form><div class="help-search-body"><div data-search-intro><h3>${escape(ui.searchIntro)}</h3><p>${escape(ui.searchHint)}</p></div><section data-search-results aria-label="${escape(ui.searchTitle)}"><p role="status" aria-live="polite" aria-atomic="true"></p><ol></ol></section></div><div class="help-search-footer"><span><kbd>↓</kbd> ${escape(ui.searchKeyboard)}</span><span><kbd>Esc</kbd> ${escape(ui.searchClose)}</span></div></dialog><a data-help-base href="${helpRoot}" hidden></a>`;
const accountScript=runtime.entryUrl?`<script type="module" data-help-runtime src="${runtime.entryUrl}"></script>`:'';
const themeLinks=runtime.themeLinks;
const videos = JSON.parse(read('videos.json'));
const videoLink = id => {
  const video = videos[id]?.[locale];
  if (!video || !/^https:\/\/www\.youtube\.com\/watch\?v=[A-Za-z0-9_-]{11}$/.test(video.url)) throw new Error(`Invalid help video: ${id}`);
  const videoId = new URL(video.url).searchParams.get('v');
  return `<figure class="guide-video"><div class="guide-video-player"><iframe src="https://www.youtube-nocookie.com/embed/${videoId}" title="${escape(video.title)}" loading="lazy" referrerpolicy="strict-origin-when-cross-origin" allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share" allowfullscreen></iframe></div><figcaption>${escape(video.description)} <a href="${escape(video.url)}" target="_blank" rel="noopener">${escape(video.title)}</a></figcaption></figure>`;
};
const bodies = new Map();
for (const page of pages) {
  let body = fs.readFileSync(path.join(source,`${page.slug || 'index'}.html`),'utf8')
    .replaceAll('{{API_REFERENCE}}',escape(apiReferenceUrl)).replaceAll('{{API_OPENAPI}}',escape(apiSchemaUrl))
    .replaceAll('{{MEASUREMENT_PRESET}}',measurementPresetUrl).replace('{{EMBED_GENERATOR}}',generator).replace('{{GUIDE_DIRECTORY}}',guideDirectory)
    .replace('{{MCP_REFERENCE}}', () => renderMcpReference(mcpReference,locale))
    .replace('{{MCP_PROMPTS}}', () => renderMcpPrompts(mcpReference,mcpPrompts,locale))
    .replace(/\{\{PREVIEW:([a-z0-9/-]+)\}\}/g, (_,id) => previewImage(id))
    .replace(/\{\{VIDEO:([a-z-]+)\}\}/g, (_,id) => videoLink(id))
    .replace(/\{\{APP_LINK:([a-z-]+)\}\}/g, (_,intent) => appLink(intent))
    .replace(/\{\{MEDIA:([a-z0-9/-]+)\}\}/g,(_,id) => {
      if (page.workflow === 'administration' && mediaWorkflows.get(id) === 'wizard') throw new Error(`Wizard screenshot in administration guide: ${id}`);
      if (!figures.has(id)) throw new Error(`Missing ${locale} help screenshot: ${id}`);
      return figures.get(id);
    }).replaceAll('{{HELP_ROOT}}',helpRoot).replaceAll('{{HELP_ASSETS}}',assetRoot).replaceAll('{{FORM_ORIGIN}}',escape(origin)).replaceAll('{{CONTACT_EMAIL}}',escape(site.contact));
  if (body.includes('{{')) throw new Error(`Unresolved help content token: ${page.id}`);
  if (page.workflow) {
    const context = ui.workflows[page.workflow];
    if (!context) throw new Error(`Unknown help workflow: ${page.workflow}`);
    body = `<p class="note" data-help-workflow="${escape(page.workflow)}">${escape(context)}</p>` + body;
  }
  bodies.set(page.id, body);
}
const apiReferenceBlock = `<section aria-labelledby="api"><h2 id="api">${escape(ui.apiReference.title)}</h2><p>${escape(ui.apiReference.description)}</p><p><a class="help-step-action" href="${escape(apiReferenceUrl)}" target="_blank" rel="noopener noreferrer" aria-label="${escape(ui.apiReference.open+' ('+ui.opensNewTab+')')}">${escape(ui.apiReference.open)}</a></p><p><a href="${escape(apiSchemaUrl)}" target="_blank" rel="noopener noreferrer" aria-label="${escape(ui.apiReference.schema+' ('+ui.opensNewTab+')')}">${escape(ui.apiReference.schema)}</a></p></section>`;
for (const category of categoryPages) bodies.set(category.id, `<p class="lead">${escape(category.description)}</p><p>${escape(category.intro)}</p>${category.category === 'integrations' ? apiReferenceBlock : ''}<h2 id="guides">${escape(ui.categoryGuides)}</h2>${articleList(category.category)}<h2 id="related">${escape(ui.categoryRelated)}</h2><ul>${categoryPages.filter(other => other.id !== category.id).map(other => `<li><a href="${href(other)}">${escape(other.label)}</a></li>`).join('')}</ul>`);
const aliases = JSON.parse(read('search_terms.json'))[locale] ?? {};
const entries = pages.filter(page => page.category).map(page => ({id:page.id,title:page.title,description:page.description,url:href(page),category:page.category,categoryLabel:categoryFor(page).label,aliases:aliases[page.id] || [],sections:articleSections(bodies.get(page.id))}));
const apiCategory = categoryPages.find(category=>category.category==='integrations');
entries.push({id:'api-reference',title:ui.apiReference.title,description:ui.apiReference.description,url:href(apiCategory)+'#api',category:'integrations',categoryLabel:apiCategory.label,aliases:['API','OpenAPI','Swagger','OAuth','DPoP'],sections:[]});
const searchData = {entries,locale,ui,helpRoot,supportUrl:origin+'/support/'};
const searchScript = 'globalThis.FestappHelpSearchData='+JSON.stringify(searchData).replace(/</g,'\\u003c')+';\n'+read('search_engine.js')+'\n'+read('search_ui.js');
const searchName = `search.${digest(searchScript)}.js`; assets[searchName] = searchScript;
for (const page of allPages) {
  const body = bodies.get(page.id);
  const toc = [...body.matchAll(/<h2 id="([^"]+)">([^<]+)<\/h2>/g)].map(([,id,label]) => `<li><a href="#${id}">${label}</a></li>`).join('');
  const canonical = origin + href(page);
  const alternateLinks = localized && !preview ? publicAlternates(origin, href(page), locales) : '';
  const category = categoryFor(page);
  const crumbs = [{name:ui.home,item:origin+publicLanguageUrl('/', locale, translated ? configuredLocale : locale)},{name:ui.help,item:origin+indexHref}];
  if (category && category.id !== page.id) crumbs.push({name:category.label,item:origin+href(category)});
  if (page.slug) crumbs.push({name:page.label,item:canonical});
  const collection = !page.slug || page.collection;
  const itemPages = !page.slug ? categoryPages : pages.filter(p => p.category === page.category);
  const structured = {'@context':'https://schema.org','@graph':[
    {'@type':collection ? 'CollectionPage' : 'TechArticle',headline:page.title,name:page.title,description:page.description,url:canonical,inLanguage:ui.languageTag,isPartOf:category && !page.collection ? {'@type':'CollectionPage',name:category.title,url:origin+href(category)} : {'@type':'WebSite',name:brand,url:origin+'/'},...(collection ? {mainEntity:{'@type':'ItemList',itemListElement:itemPages.map((item,i) => ({'@type':'ListItem',position:i+1,name:item.title,url:origin+href(item)}))}} : {})},
    {'@type':'BreadcrumbList',itemListElement:crumbs.map((crumb,i) => ({'@type':'ListItem',position:i+1,...crumb}))}
  ]};
  const json = JSON.stringify(structured).replace(/</g,'\\u003c');
  const breadcrumb = crumbs.map((crumb,i) => i === crumbs.length-1 ? `<span aria-current="page">${escape(crumb.name)}</span>` : `<a href="${escape(crumb.item.slice(origin.length))}">${escape(crumb.name)}</a>`).join(' / ');
  const languageLinks = localized ? publicLanguageSwitch(href(page), locale, locales) : '';
  const shell = renderSiteShell({
    locale, brand, contact:site.contact, helpPath:indexHref, helpLabel:ui.help,
    accountHeader:!!accountScript, brandAssetBase:assetRoot, content:site,
    regional:selected.template === 'regional', languageLinks,
  });
  const html = `<!doctype html><html lang="${locale}"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light">${publicThemeHead}${localized ? `<meta name="festapp-public-languages" content="${locales.join(',')}">` : ''}<meta name="referrer" content="no-referrer"><title>${escape(page.seoTitle)} | ${escape(brand)}</title><meta name="description" content="${escape(page.description)}"><meta name="robots" content="${preview ? 'noindex,nofollow' : 'index,follow'}">${preview ? '' : `<link rel="canonical" href="${canonical}">`}${alternateLinks}<meta property="og:type" content="${collection ? 'website' : 'article'}"><meta property="og:title" content="${escape(page.seoTitle)}"><meta property="og:description" content="${escape(page.description)}"><meta property="og:url" content="${canonical}"><meta property="og:site_name" content="${escape(brand)}">${socialMeta}<meta name="twitter:title" content="${escape(page.seoTitle)} | ${escape(brand)}"><meta name="twitter:description" content="${escape(page.description)}"><link rel="icon" href="/favicon.ico">${themeLinks}<link rel="stylesheet" href="${assetRoot}${cssName}"><script type="application/ld+json">${json}</script><script src="${assetRoot}${searchName}" defer></script><script src="${assetRoot}${jsName}" defer></script><noscript><style>.auth-pending :is(.header-signin,.header-cta){visibility:visible;pointer-events:auto}</style></noscript></head><body data-page="help">${publicThemeBody}<a class="skip-link" href="#main">${escape(ui.skip)}</a>${shell.header}${searchChrome}
<div class="help-layout"><aside class="help-sidebar"><p>${escape(ui.categoryNav)}</p><nav aria-label="${escape(ui.guides)}">${navigation(page)}</nav></aside><details class="help-mobile-menu"><summary>${escape(ui.mobileGuides)}</summary><nav aria-label="${escape(ui.guides)}">${navigation(page)}</nav></details>
<main id="main" class="help-main"><nav class="breadcrumb" aria-label="${escape(ui.breadcrumb)}">${breadcrumb}</nav><h1>${escape(page.title)}</h1><div data-help-browse>${page.slug && toc ? `<details class="guide-toc"><summary>${escape(ui.onThisPage)}</summary><ul>${toc}</ul></details>` : ''}${body}<div class="guide-related"><p>${escape(ui.related)}</p>${category && !page.collection ? `<a href="${href(category)}">${escape(category.label)}</a>` : ''}<a href="${helpRoot}">${escape(ui.allGuides)}</a><a href="/support/">${escape(ui.support)}</a></div></div></main></div>${shell.footer}${accountScript}</body></html>\n`;
  const folder = path.join(target,page.slug); fs.mkdirSync(folder,{recursive:true}); writeIfChanged.writeFileSync(path.join(folder,'index.html'),translated ? publicDocumentLinks(html, locale, configuredLocale, helpRoot) : html);
}
fs.mkdirSync(path.join(target,'assets'),{recursive:true});
for (const [name,data] of Object.entries(assets)) {const file=path.join(target,'assets',name);fs.mkdirSync(path.dirname(file),{recursive:true});writeIfChanged.writeFileSync(file,data);}
if (translated && !preview) {
  writeIfChanged.syncTree(path.join(target, 'assets'), path.join(outputRoot, assetRoot.slice(1)));
  fs.rmSync(path.join(target, 'assets'), {recursive:true, force:true});
}
writeIfChanged.syncTree(target,destination);
console.log(`Rendered ${allPages.length} ${locale} help pages.`);
if (localized && !translated && !preview) for (const language of locales.slice(1)) {
  const args = ['--config', configPath, '--output-root', outputRoot, '--localized', '--locale', language];
  if (arg('--built-index')) args.push('--built-index', arg('--built-index'));
  execFileSync(process.execPath, [fileURLToPath(import.meta.url), ...args], {stdio:'inherit'});
}
if (!translated && (!arg('--output') || arg('--built-index'))) {
  const sitemap = path.join(path.dirname(destination), 'sitemap.xml');
  if (fs.existsSync(sitemap)) {
    const original = fs.readFileSync(sitemap,'utf8').replace(/\s*<url><loc>https:\/\/[^<]+\/(?:napoveda|help)\/[^<]*<\/loc><\/url>/g,'');
    const entries = allPages.flatMap(page => (localized ? locales : [locale])
      .map(language => `  <url><loc>${origin}${publicLanguageUrl(href(page), language, locale)}</loc></url>`)).join('\n');
    writeIfChanged.writeFileSync(sitemap,original.replace('</urlset>',entries+'\n</urlset>'));
  }
}
