// Steam's current client shows its window well before Millennium applies the theme
// (SteamClientHomebrew/Millennium#1039), so the default look flashes at startup. Remember what
// Millennium put in the main window last time and put a copy of it there early, then drop the copy
// once Millennium's own stylesheets are in. The patch in backend/main.lua inserts it while Steam
// creates the window; this file does it at plugin load if that patch did not apply.

const STORAGE_KEY = 'kitsune-mica.early-theme';
const MAIN_WINDOW = 'SP Desktop_uid0';
const THEME_LINKS = 'link[rel="stylesheet"][href^="https://millennium.host/v1/themes/"]';
const EARLY_ATTR = 'data-kitsune-early';
// Same file for the browser, different href for Millennium: it skips a stylesheet whose exact
// href is already in the document, and its own copy has to go in as usual.
const EARLY_SUFFIX = '#kitsune-early';
const STYLE_IDS = ['MillenniumQuickCss', 'SystemAccentColorInject', 'GlobalColors', 'RootColors'];
const EARLY_CLASSES = ['MillenniumWindow_MainSteamWindow', 'kitsune-mica'];

const POLL_MS = 100;
const WAIT_FOR_THEME_MS = 30000;
const WAIT_FOR_SHEETS_MS = 5000;
const SETTLE_MS = 300;

interface Snapshot {
	styles: { id: string; css: string }[];
	links: string[];
}

const log = (text: string) => console.log(`[kitsune-mica] early theme: ${text} (at ${Math.round(performance.now())} ms)`);

const mainDocument = (): Document | undefined => (window as any).g_PopupManager?.GetExistingPopup?.(MAIN_WINDOW)?.window?.document;

const officialLinks = (doc: Document) => [...doc.querySelectorAll<HTMLLinkElement>(`${THEME_LINKS}:not([${EARLY_ATTR}])`)];

const officialStyles = (doc: Document) =>
	[...doc.querySelectorAll<HTMLStyleElement>(`style:not([${EARLY_ATTR}])`)].filter((s) => STYLE_IDS.includes(s.id) || s.id.startsWith('millennium-'));

function readSnapshot(): Snapshot | null {
	try {
		const snap = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? 'null');
		return Array.isArray(snap?.links) && Array.isArray(snap?.styles) && snap.links.length ? snap : null;
	} catch {
		return null;
	}
}

function saveSnapshot(doc: Document) {
	const links = officialLinks(doc).map((l) => l.href);
	if (!links.length) return;
	const styles = officialStyles(doc).map((s) => ({ id: s.id, css: s.textContent ?? '' }));
	const next = JSON.stringify({ styles, links } satisfies Snapshot);
	if (next !== localStorage.getItem(STORAGE_KEY)) localStorage.setItem(STORAGE_KEY, next);
}

function insertCopy(doc: Document, snap: Snapshot) {
	const nodes: HTMLElement[] = snap.styles.map(({ css }) => Object.assign(doc.createElement('style'), { textContent: css }));
	for (const href of snap.links) {
		nodes.push(Object.assign(doc.createElement('link'), { rel: 'stylesheet', href: href + EARLY_SUFFIX }));
	}
	for (const node of nodes) node.setAttribute(EARLY_ATTR, '');
	doc.documentElement.classList.add(...EARLY_CLASSES);
	doc.head.append(...nodes);
}

const removeCopy = (doc: Document) => doc.querySelectorAll(`[${EARLY_ATTR}]`).forEach((n) => n.remove());

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

async function waitUntil(check: () => boolean, limitMs: number): Promise<boolean> {
	const end = performance.now() + limitMs;
	while (!check()) {
		if (performance.now() > end) return false;
		await sleep(POLL_MS);
	}
	return true;
}

/** Keep the stored copy current: theme options add and remove stylesheets while Steam runs. */
function watch(doc: Document) {
	let timer: ReturnType<typeof setTimeout> | undefined;
	const save = () => {
		try {
			saveSnapshot(doc);
		} catch {}
	};
	new MutationObserver(() => {
		clearTimeout(timer);
		timer = setTimeout(save, 1000);
	}).observe(doc.head, { childList: true, subtree: true, characterData: true });
	save();
}

export async function startEarlyTheme(): Promise<void> {
	let doc: Document | undefined;
	try {
		doc = mainDocument();
		const snap = readSnapshot();
		if (doc?.querySelector(`[${EARLY_ATTR}]`)) {
			log('copy already in the window');
		} else if (doc && snap && !officialLinks(doc).length) {
			insertCopy(doc, snap);
			log(`copy of ${snap.links.length} stylesheets inserted`);
		}

		// Millennium marks every window it has handled, with or without a theme.
		const handled = () => !!(doc = doc ?? mainDocument()) && (officialLinks(doc).length > 0 || doc.documentElement.hasAttribute('data-millennium-plugin'));
		await waitUntil(handled, WAIT_FOR_THEME_MS);
		if (doc && !officialLinks(doc).length) await waitUntil(() => officialLinks(doc!).length > 0, SETTLE_MS * 3);
		if (!doc) return;
		if (!officialLinks(doc).length) {
			// No theme this time (disabled, or CSS injection is off): forget the old one.
			localStorage.removeItem(STORAGE_KEY);
			log('Millennium applied no theme, copy dropped');
			return;
		}
		log("Millennium's stylesheets are in");

		const target = doc;
		await waitUntil(() => officialLinks(target).every((l) => l.sheet), WAIT_FOR_SHEETS_MS);
		await sleep(SETTLE_MS);
		log("Millennium's stylesheets are loaded, copy removed");
		watch(target);
	} catch (e) {
		log(`failed: ${e}`);
	} finally {
		if (doc) removeCopy(doc);
	}
}
