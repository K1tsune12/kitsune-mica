import { callable, ConfirmModal, definePlugin, DialogControlsSection, IconsModule, pluginSelf, showModal, ToggleField } from '@steambrew/client';
import { startEarlyTheme } from './earlyTheme';
import { UpdateCheckField } from './UpdateCheck';

type OpenFunction = (url?: string | URL, target?: string, features?: string, replace?: boolean) => Window | null;

// Steam builds popups as about:blank?createflags=N (EWindowCreationFlags). Every client popup
// carries Hidden (2) at creation; the friends list and chat windows add Resizable (16) and dialog
// popups add ApplyBrowserScaleToDimensions (4096). Those become Hidden|Resizable|Composited (274):
// Composited is what lets the DWM blur show through. Minimized (1) is kept as it was, since the
// friends list opens with it when Steam starts minimized.
const FLAG_MINIMIZED = 1;
const TARGET_WINDOW_FLAGS = [4114, 2, 18];
const NEW_WINDOW_FLAG = 274;

function rewriteFlags(url: string | URL): string | URL {
	// A relative or odd URL makes new URL() throw; this hook replaces Steam's window.open, so a
	// throw here would stop the window from opening at all. Leave such URLs untouched.
	try {
		const parsedUrl = new URL(url);
		const raw = parsedUrl.searchParams.get('createflags');
		if (raw === null) return url;
		const flags = parseInt(raw, 10);
		if (!TARGET_WINDOW_FLAGS.includes(flags & ~FLAG_MINIMIZED)) return url;
		parsedUrl.searchParams.set('createflags', String(NEW_WINDOW_FLAG | (flags & FLAG_MINIMIZED)));
		return parsedUrl.toString();
	} catch {
		return url;
	}
}

const HOOKED = Symbol.for('kitsune-mica.open');

// Steam opens some popups from another popup (owner_window.open), so the hook goes on every
// window this plugin sees open, not just the main one.
function hookOpen(target: Window) {
	try {
		if ((target as any)[HOOKED]) return;
		const originalOpen: OpenFunction = target.open.bind(target);
		target.open = function (url?: string | URL, name?: string, features?: string, replace?: boolean): Window | null {
			if (!url) return originalOpen(url, name, features, replace);
			const win = originalOpen(rewriteFlags(url), name, features, replace);
			if (win) hookOpen(win);
			// The new window only exists after originalOpen returns, so patch afterwards.
			// The backend throttles calls to one per 3 s; the second pass catches windows
			// that open while a previous patch was still inside that window.
			setTimeout(() => callable<[]>('PatchAllWindows')(), 500);
			setTimeout(() => callable<[]>('PatchAllWindows')(), 3600);
			return win;
		} as OpenFunction;
		(target as any)[HOOKED] = true;
	} catch {}
}

startEarlyTheme();
hookOpen(window);

const ShowAlertMessage = (strTitle: string, strMessage: string) => showModal(<ConfirmModal strTitle={strTitle} strDescription={strMessage} />);

const { useState, useEffect } = (window as any).SP_REACT as {
	useState: <T>(v: T) => [T, (v: T) => void];
	useEffect: (cb: () => void, deps?: unknown[]) => void;
};

const getSteadyGlass = callable<[], string>('GetSteadyGlass');
const setSteadyGlass = callable<[{ enabled: boolean }], string>('SetSteadyGlass');

// Settings page in Millennium's sidebar.
const SettingsPanel = () => {
	const [steady, setSteady] = useState<boolean | null>(null);
	useEffect(() => {
		getSteadyGlass().then((v) => setSteady(v === 'true'));
	}, []);

	// These components come from the Millennium runtime; if a Steam update leaves one undefined,
	// React would throw and take the whole settings page down. Render what exists instead.
	const Section = DialogControlsSection ?? 'div';
	if (!ToggleField) {
		return (
			<Section>
				<UpdateCheckField />
			</Section>
		);
	}

	return (
		<Section>
			<ToggleField
				label="Same glass with or without focus"
				description="Keeps Steam's clear glass when its window is active. Off: Windows draws the active window darker and greyer, like Mica."
				checked={steady ?? true}
				disabled={steady === null}
				onChange={(checked: boolean) => {
					setSteady(checked);
					setSteadyGlass({ enabled: checked }).then((v) => setSteady(v === 'true'));
				}}
			/>
			<UpdateCheckField />
		</Section>
	);
};

export default definePlugin(() => {
	pluginSelf.ShowAlertMessage = ShowAlertMessage;
	// Kitsune fix: patch the main Steam window (and any other already-open windows) on plugin load.
	// Upstream dwmx only patches via the window.open hook above, which misses the main window
	// since it's created natively by CEF before this hook runs.
	callable<[]>('PatchAllWindows')();
	return {
		title: 'Kitsune Mica',
		icon: IconsModule?.Settings ? <IconsModule.Settings /> : undefined,
		content: <SettingsPanel />,
	} as any;
});
