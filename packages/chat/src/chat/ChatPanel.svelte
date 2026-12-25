<!-- SPDX-License-Identifier: BUSL-1.1 -->
<!-- Copyright (c) 2026 Amplitude Solutions Ltd -->

<script lang="ts">
	import { getMessagesContext } from '../message-context.js';
	import ChatScroll from './ChatScroll.svelte';
	import ChatThread from './ChatThread.svelte';
	import ChatBubble from './ChatBubble.svelte';
	import ChatTurnPanel from './ChatTurnPanel.svelte';
	import ChatInput from './ChatInput.svelte';
	import ConversationList from './ConversationList.svelte';
	import AssistantWelcome from './AssistantWelcome.svelte';
	import WelcomeRecentChats from './WelcomeRecentChats.svelte';
	import UsageMeter from './UsageMeter.svelte';
	import Icon from './Icon.svelte';
	import { applyChunkToParts, appendTextPart, type AgentPart } from './tool-call-helpers.js';
	import { reconstructTurns } from './reconstruct-turns.js';
	import { AssistantNetworkError, HttpAssistantError } from '../driver/errors.js';
	import { runCatchup } from '../driver/catchup.js';
	import {
		isNavigateChunk,
		isWorkspaceNavigateChunk,
		parseGoToPage,
		parseNavigateTarget,
		type GoToPageArgs,
		type NavigateTargetArgs
	} from './ui-tools.js';
	import type { AssistantDriver } from '../driver/AssistantDriver.js';
	import type {
		AssistantUsage,
		Conversation,
		StreamChunk,
		Turn as TurnRow
	} from '../driver/types.js';
	import {
		clearAssistantDraft,
		RAIL_WIDTH_DEFAULT,
		RAIL_WIDTH_MAX,
		RAIL_WIDTH_MIN,
		readAssistantConvCollapsed,
		writeAssistantConvCollapsed,
		readAssistantDraft,
		writeAssistantDraft
	} from './assistantWindowState.js';
	import {
		assistantContextSignature,
		readAssistantLastConversation,
		writeAssistantLastConversation
	} from './assistantLastConversation.js';

	const messageContext = getMessagesContext();
	const m = $derived(messageContext.current);

	/**
	 * Reusable chat core — the full body of the assistant surface:
	 * conversation rail, thread, composer, and the turn logic (`handleSend`,
	 * part accumulation, UI-tool chunk handling, cancel).
	 *
	 * The package mounts it twice, on the same core:
	 * - `<facet-assistant-window>` (floating) — inside the draggable
	 *   `AssistantWindow` shell; open state persists.
	 * - `<facet-assistant>` (inline) — fills the host's container; the host
	 *   owns the layout.
	 *
	 * Both mounts scope to one app's assistant: `context` filters the rail
	 * (`{kind: 'app', app_id}`) and `createConversation` posts to the
	 * per-app create route through the driver. The backend owns everything
	 * else — model, prompt, tool set.
	 *
	 * A `403` from the create or stream route means the assistant is not
	 * available for this app (disabled, wrong role) — the panel renders a
	 * dedicated denial state and hides the composer. A spent budget (`429`)
	 * renders the budget notice on the turn, as on any other error.
	 *
	 * Mode-specific behaviour is injected through props:
	 * - `context` scopes the conversation rail. When it changes, the panel
	 *   resets — each context carries its own conversation set.
	 * - `createConversation` is the conversation factory for the new action.
	 * - `pageContext` returns the `[Page context: …]` prefix sent above each
	 *   message. Leave it out on surfaces with no page awareness.
	 * - `navigate` runs the `go_to_page` UI tool on the live stream, and
	 *   `navigateWorkspace` the workspace `navigate` tool. Only live chunks
	 *   reach them — replayed turns go through `reconstructTurns`, so history
	 *   never re-navigates.
	 * - `configured` is the unconfigured-assistant posture: `false` keeps the
	 *   window (and any history) browsable but disables new conversations and
	 *   the composer, with an explanatory message.
	 *
	 * The rail width persists only when the host binds it
	 * (`bind:railWidth`); the bounds live in `assistantWindowState.ts` next
	 * to the storage keys.
	 */

	let {
		driver,
		/** Context filter each rail fetch is scoped to. For the app assistant:
		 * `{kind: 'app', app_id}`. */
		context = {},
		/** Creates a new conversation in the app assistant's own mode. */
		createConversation,
		/** Returns the `[Page context: …]` prefix sent above each message. */
		pageContext = undefined,
		/** Executes the `go_to_page` UI tool on the live stream. */
		navigate = undefined,
		/** Executes the workspace `navigate` UI tool on the live stream. */
		navigateWorkspace = undefined,
		/** Divider label at the top of the thread. */
		daymark = undefined,
		/** Static chip rendered above the composer (e.g. the app's name). */
		contextHint = '',
		/** Assistant header rendered once per agent turn. Empty hides the header. */
		agentName = '',
		/** Role tag next to the assistant name. */
		agentTag = '',
		/** Composer placeholder. */
		placeholder = m.assistant_input_placeholder(),
		/** Welcome-screen subtitle — the surface's one-line pitch. */
		welcomeSubtitle = m.assistant_welcome_subtitle(),
		/** Welcome-screen example prompts. */
		welcomeExamples = [
			m.assistant_welcome_example_access(),
			m.assistant_welcome_example_types(),
			m.assistant_welcome_example_recent(),
			m.assistant_welcome_example_changes()
		],
		/** Whether an AI provider is configured for the installation. `false`
		 * keeps the window (and any history) browsable but disables new
		 * conversations and the composer, with an explanatory message. */
		configured = true,
		/** Conversation-rail width, two-way bindable so the host can persist it. */
		railWidth = $bindable(RAIL_WIDTH_DEFAULT)
	}: {
		driver: AssistantDriver;
		context?: Record<string, unknown>;
		createConversation: () => Promise<Conversation>;
		pageContext?: () => string;
		navigate?: (args: GoToPageArgs) => void;
		navigateWorkspace?: (target: NavigateTargetArgs) => void;
		daymark?: string;
		contextHint?: string;
		agentName?: string;
		agentTag?: string;
		placeholder?: string;
		welcomeSubtitle?: string;
		welcomeExamples?: string[];
		configured?: boolean;
		railWidth?: number;
	} = $props();

	type Turn =
		| { id: number; kind: 'user'; content: string }
		| { id: number; kind: 'agent'; parts: AgentPart[]; streaming: boolean };

	/**
	 * Live turn state of one conversation. Streams write their chunks into a
	 * per-conversation entry, never into a shared array — so selecting
	 * another conversation mid-stream cannot corrupt the other thread, and
	 * N conversations can generate in parallel.
	 */
	interface ConvSession {
		/** The thread as rendered — history rows plus the live exchange. */
		turns: Turn[];
		/** Accumulated parts of the live agent turn (streaming only). */
		parts: AgentPart[];
		/** True while a live SSE stream is attached to this conversation. */
		streaming: boolean;
		/** Turns before the live `[user, placeholder]` pair — the suffix a
		 * catch-up rebuild replaces with server truth. */
		baseLen: number;
		/** Local id of the live agent turn (streaming only). */
		agentTurnId: number;
		/** Server cancel token of the in-flight turn, when known. */
		turnToken: string | null;
		/** The stop action posted a cancel; a transport break renders the
		 * cancelled note instead of the raw error. */
		cancelIntent: boolean;
		/** Messages typed while the turn was generating, drained FIFO on
		 * settle. The backend's one-running-turn rule (409) makes any other
		 * policy impossible, so exactly one message drains per settle. */
		pending: string[];
	}

	let conversation = $state<Conversation | null>(null);
	/** Per-conversation live state. Read through the derived `turns`. */
	const sessions = new Map<string, ConvSession>();

	/** Monotonic counter for stable turn keys. */
	let turnSeq = 0;
	/** Bumped on every write into any session — drives the derived reads. */
	let sessionsVersion = $state(0);
	/** True while the SELECTED conversation is generating (live stream or an
	 * orphan watch) — the composer lock. Other conversations may generate in
	 * parallel; their streams keep filling their own sessions in the
	 * background and the rail stays navigable. */
	let busy = $state(false);
	/** Server cancel token of the in-flight turn on the selected
	 * conversation — the stop button. `null` when idle. */
	let currentTurnToken = $state<string | null>(null);
	/** True while the SELECTED conversation shows an orphaned running turn —
	 * the backend generates, but this surface has no live stream to queue
	 * sends against. `busy` (thinking state, Stop button) plus this lock
	 * keeps the composer inert. */
	let orphanLocked = $state(false);
	/** Generation counter for conversation selections — a `listTurns`
	 * response that belongs to an older selection is discarded. */
	let selectSeq = 0;
	/** Generation counter for orphan watches — bumping it cancels the
	 * in-flight watch: it stops polling and writes nothing. */
	let watchToken = 0;
	let error = $state<string | null>(null);
	/** The composer text, bound to `ChatInput`. It mirrors the persisted draft
	 * of the selected conversation: the assistant window unmounts on close, so
	 * a typed-but-unsent prompt survives in `sessionStorage` instead of being
	 * destroyed with the component. */
	let inputText = $state('');
	/** Bound composer instance — an example pick moves focus into it. */
	let composer = $state<{ focus(): void } | undefined>(undefined);
	/** The conversation whose draft `inputText` currently holds. `null` is the
	 * not-yet-created conversation — a prompt typed before the first send.
	 * The tracker stops the persist effect from writing one conversation's
	 * text under another's key on a switch. */
	let draftOwner = $state<string | null>(null);
	/** Unconfigured posture: no provider resolves for this installation. The
	 * window stays open and history stays readable, but nothing may create a
	 * conversation or send a turn — the message explains the posture and
	 * names the fix (system settings). */
	let unconfigured = $derived(!configured);
	/** Bump to force ConversationList to reload after a turn lands. */
	let listVersion = $state(0);
	/** When true, the conversation rail is hidden (mounted but display:none).
	 * Persisted so the user's chosen layout survives a reload. */
	let convCollapsed = $state(readAssistantConvCollapsed());
	/** Set when the backend answers `403` on create or stream: the assistant
	 * is unavailable for this app. Renders the denial state and hides the
	 * composer; resets with the context. */
	let accessDenied = $state(false);

	// Persist the rail collapse only on a real change; the seeded value never
	// rewrites storage on mount.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastConvCollapsed = convCollapsed;
	$effect(() => {
		if (convCollapsed !== lastConvCollapsed) {
			lastConvCollapsed = convCollapsed;
			writeAssistantConvCollapsed(convCollapsed);
		}
	});
	/** Rolling-window usage meter data. `null` hides the meter — unlimited
	 * budget, or the usage fetch failed (never blocks the chat). */
	let usage = $state<AssistantUsage | null>(null);

	/** The thread of the selected conversation (empty when none selected).
	 *
	 * Reads `sessionsVersion` directly and copies the session's arrays: a
	 * derived downstream of another derived only re-runs when the upstream
	 * OUTPUT reference changes, and a plain property read on the session
	 * object is not tracked. A fresh shallow copy per recompute keeps the
	 * each-blocks honest. */
	const turns = $derived.by<Turn[]>(() => {
		void sessionsVersion;
		const s = conversation ? sessions.get(conversation.id) : null;
		return s ? [...s.turns] : [];
	});
	/** Queued messages of the selected conversation, rendered as dimmed
	 * pending bubbles above the composer. Same copy rule as `turns`. */
	const pendingMessages = $derived.by<string[]>(() => {
		void sessionsVersion;
		const s = conversation ? sessions.get(conversation.id) : null;
		return s ? [...s.pending] : [];
	});

	// Reset when the context changes — each context (e.g. each app) carries
	// its own conversation set. The key comparison (not object identity)
	// decides, because hosts build a fresh context object on every render.
	// The guard ensures the reset fires only on a real change.
	// svelte-ignore state_referenced_locally — intentional initial seeding.
	let lastContextKey = JSON.stringify(context);
	$effect(() => {
		const key = JSON.stringify(context);
		if (key === lastContextKey) return;
		lastContextKey = key;
		cancelWatch();
		sessions.clear();
		sessionsVersion++;
		conversation = null;
		error = null;
		inputText = '';
		draftOwner = null;
		busy = false;
		currentTurnToken = null;
		orphanLocked = false;
		accessDenied = false;
	});

	/**
	 * Session restore — a host may remount the panel (a shell change, a
	 * layout swap), and this component state dies with the unmount. Re-open
	 * the conversation the user was reading, from the module-level session
	 * memory. A stored id that no longer resolves (a deleted conversation) is
	 * forgotten; a transport error keeps it so the next mount retries. A
	 * selection made while the fetch runs wins — the restore never fights
	 * the user.
	 *
	 * Keyed on the context signature, not object identity: hosts rebuild the
	 * context object on every re-render, and only a real context change may
	 * re-run the restore.
	 */
	let restoreSeq = 0;
	let lastRestoredKey: string | null = null;
	$effect(() => {
		const key = assistantContextSignature(context);
		if (key === lastRestoredKey) return;
		lastRestoredKey = key;
		const storedId = readAssistantLastConversation(context);
		if (!storedId) return;
		const seq = ++restoreSeq;
		driver
			.getConversation(storedId)
			.then((conv) => {
				if (seq !== restoreSeq) return;
				if (!conv) {
					writeAssistantLastConversation(context, null);
					return;
				}
				if (conversation) return;
				void handleSelect(conv);
			})
			.catch(() => {
				// Transient failure — the memory stays, the next mount retries.
			});
	});

	/**
	 * Draft persistence — two effects, both restoring and saving the composer
	 * text per conversation in `sessionStorage`:
	 *
	 * - The restore effect tracks the selected conversation and writes its
	 *   saved draft into the composer, then marks it the owner.
	 * - The persist effect saves every composer change under the owner's key.
	 *   It reads `draftOwner` first, so it subscribes to the owner, not to the
	 *   conversation — a switch runs restore (owner reassigned) before persist
	 *   ever sees the new conversation with the old text.
	 *
	 * The composer clears on a successful send (`ChatInput` empties its bound
	 * value); the empty write drops the key. Closing the assistant window
	 * unmounts this component, and the next mount restores the draft.
	 */
	$effect(() => {
		const convId = conversation?.id ?? null;
		const saved = readAssistantDraft(convId);
		inputText = saved;
		draftOwner = convId;
	});

	$effect(() => {
		const owner = draftOwner;
		writeAssistantDraft(owner, inputText);
	});

	/** Cancels the in-flight orphan watch, if any. The superseded watch's
	 * `finally` sees the token mismatch and leaves the panel flags alone —
	 * the caller owns them from here. */
	function cancelWatch(): void {
		watchToken++;
	}

	/** The session record of a conversation, created empty on first touch. */
	function sessionOf(convId: string): ConvSession {
		let s = sessions.get(convId);
		if (!s) {
			s = {
				turns: [],
				parts: [],
				streaming: false,
				baseLen: 0,
				agentTurnId: 0,
				turnToken: null,
				cancelIntent: false,
				pending: []
			};
			sessions.set(convId, s);
		}
		return s;
	}

	/** Replaces one session's thread and marks the derived reads stale. */
	function setTurns(convId: string, next: Turn[]): void {
		sessionOf(convId).turns = next;
		sessionsVersion++;
	}

	/** Writes the streaming parts into the live agent turn of a session. */
	function patchAgentTurn(convId: string): void {
		const s = sessionOf(convId);
		s.turns = s.turns.map((t, i) =>
			i === s.baseLen + 1 && t.kind === 'agent'
				? { ...t, parts: s.parts, streaming: s.streaming }
				: t
		);
		sessionsVersion++;
	}

	/** Applies the settle of one conversation's in-flight turn: release its
	 * live-stream state, then drain one queued message (FIFO) back into the
	 * send path. The backend allows one running turn per conversation —
	 * the drain can only start here, when the previous turn is over. */
	function settleSession(convId: string): void {
		const s = sessionOf(convId);
		s.streaming = false;
		s.turnToken = null;
		s.cancelIntent = false;
		sessionsVersion++;
		if (conversation?.id === convId) {
			busy = false;
			orphanLocked = false;
			currentTurnToken = null;
		}
		if (s.pending.length > 0) {
			const [next, ...rest] = s.pending;
			s.pending = rest;
			sessionsVersion++;
			// Re-enter the send path for the drained message. `runTurn`
			// re-locks the session synchronously before its first await.
			if (next !== undefined) void runTurn(convId, next);
		}
	}

	// Usage meter: fetched once on mount, in the background — the chat never
	// waits for it, and a failure just leaves the meter hidden.
	$effect(() => {
		driver
			.getUsage()
			.then((u: AssistantUsage) => (usage = u))
			.catch(() => (usage = null));
	});

	/** True when an error is the assistant-unavailable denial (403). */
	function isAccessDenied(err: unknown): boolean {
		return err instanceof HttpAssistantError && err.status === 403;
	}

	async function handleSelect(selected: Conversation) {
		// Re-clicking the selected row is a no-op — the thread is already on
		// screen, and a watch, if any, keeps running.
		if (selected.id === conversation?.id) return;

		// Anything in flight belongs to the previous selection: cancel its
		// watch and release the composer lock before loading the new one.
		// A live stream on the other conversation keeps running — its chunks
		// fill that conversation's own session, so switching cannot corrupt
		// anything; re-selecting it finds the entry still live.
		cancelWatch();
		busy = false;
		orphanLocked = false;
		currentTurnToken = null;

		// Rapid row clicks resolve out of order — a `listTurns` response that
		// belongs to an older selection is discarded.
		const seq = ++selectSeq;
		conversation = selected;
		// Session memory: a remounted panel can re-open this conversation.
		writeAssistantLastConversation(context, selected.id);
		error = null;
		const s = sessionOf(selected.id);

		// A live stream (or a queue already draining) owns this conversation's
		// thread — its entry is ahead of the server rows, and a refetch would
		// overwrite the running turn with stale history.
		if (s.streaming || s.pending.length > 0) {
			busy = true;
			currentTurnToken = s.turnToken;
			sessionsVersion++;
			return;
		}

		try {
			const listed = await driver.listTurns(selected.id);
			if (seq !== selectSeq) return;
			setTurns(selected.id, turnsFromRows(listed));

			// A running row means the backend is generating right now — this
			// device was not attached to its stream (page reload, another
			// device). The persisted user input plus the live thinking
			// placeholder already sit in the turns (turnsFromRows emitted them);
			// lock the composer and watch the turn. The row carries the cancel
			// token, so the stop button works against the in-flight turn.
			const running = listed.find((row) => row.status === 'running');
			const current = sessionOf(selected.id);
			const placeholder = current.turns.find((t) => t.kind === 'agent' && t.streaming);
			if (running && placeholder && placeholder.kind === 'agent') {
				busy = true;
				orphanLocked = true;
				currentTurnToken = running.turn_token ?? null;
				// Turns before the running row's block — the suffix the catch-up
				// tick replaces with server truth.
				const baseLen = turnsFromRows(listed.slice(0, listed.indexOf(running))).length;
				void watchOrphanedTurn(selected.id, placeholder.id, baseLen);
			}
		} catch (err) {
			if (seq !== selectSeq) return;
			error = m.assistant_turns_load_failed({ message: (err as Error).message });
		}
	}

	/**
	 * Maps persisted server turn rows onto the UI turn list. A terminal
	 * `error` or `capped` turn renders the user bubble, the partial
	 * exchange, plus a plain error segment, matching the live-stream
	 * `> Error:` rendering. A capped row keeps the partial exchange — the
	 * tool-call loop hit the agent's iteration cap — and replays it on the
	 * next turn.
	 *
	 * A `running` row renders its checkpointed partial exchange (the backend
	 * writes completed iterations into the row while it generates) above a
	 * live thinking placeholder, so a surface that loads the history
	 * mid-generation shows the same picture the live stream would. Exactly
	 * one row can run per conversation, and it is always the latest.
	 */
	function turnsFromRows(rows: TurnRow[]): Turn[] {
		return rows.flatMap((row) => {
			if (row.status === 'running') {
				const user = reconstructTurns(row.request_messages, row.response_messages, false).map(
					(ut) => ({
						...ut,
						id: ++turnSeq
					})
				) as Turn[];
				user.push({ id: ++turnSeq, kind: 'agent', parts: [], streaming: true });
				return user;
			}
			const base = reconstructTurns(
				row.request_messages,
				row.response_messages,
				row.status === 'cancelled'
			).map((ut) => ({
				...ut,
				id: ++turnSeq
			})) as Turn[];
			if (row.status === 'error' || row.status === 'capped') {
				base.push({
					id: ++turnSeq,
					kind: 'agent',
					parts: [
						{
							type: 'text',
							content: m.assistant_error_line({
								message: row.error ?? m.assistant_turn_failed()
							})
						}
					],
					streaming: false
				});
			}
			return base;
		});
	}

	/** The `+ New` action: return to the welcome state. The conversation is
	 * created lazily on the first send, so an empty conversation is never
	 * persisted. */
	function handleNew(): void {
		if (unconfigured) return;
		cancelWatch();
		busy = false;
		orphanLocked = false;
		currentTurnToken = null;
		conversation = null;
		// An intentional welcome — forget the conversation so a remount does
		// not drag it back.
		writeAssistantLastConversation(context, null);
		error = null;
	}

	/** Creates a conversation and selects it — the lazy creation behind the
	 * first send from the welcome state. Returns the conversation, or `null`
	 * when creation failed (the error is surfaced). */
	async function createConversationAndSelect(): Promise<Conversation | null> {
		try {
			const created = await createConversation();
			conversation = created;
			// Same session memory as handleSelect — the lazy creation from the
			// welcome state is a selection too.
			writeAssistantLastConversation(context, created.id);
			sessionOf(created.id); // seed the empty session
			sessionsVersion++;
			error = null;
			listVersion++;
			return created;
		} catch (err) {
			if (isAccessDenied(err)) {
				accessDenied = true;
				error = null;
				return null;
			}
			error = m.assistant_conversation_create_failed({ message: (err as Error).message });
			return null;
		}
	}

	/**
	 * Watches an orphaned running turn — one this surface is not consuming
	 * a stream for — until the backend settles it, then rebuilds the thread
	 * from server truth. Two callers:
	 *
	 * - `handleSelect`, when the loaded history contains a `running` row
	 *   (page reload or another device while the backend keeps generating);
	 * - `runTurn`, when the SSE body broke mid-turn (network switch, tab
	 *   frozen long enough to drop the socket).
	 *
	 * Polls `latestTurn` on the catch-up cadence. Each poll that finds the
	 * turn still running rebuilds the running block from the summary's
	 * messages, so the checkpointed partial exchange grows on screen while
	 * the backend generates. On `settled` the row is terminal, so the
	 * refetch renders the full reply, trace, and cancel / error markers. On
	 * any other outcome (timeout budget spent, status endpoint unreachable)
	 * the note turn keeps its partial content and gets the
	 * still-generating marker — honest about the ambiguity — and the
	 * composer is released so the user can keep working. A reopen of the
	 * conversation catches up through `listTurns`.
	 *
	 * `noteTurnId` is the stable id of the agent turn carrying the partial
	 * state: the local streaming turn for the send path, the placeholder turn
	 * for `handleSelect`. The running row's rendering is a contiguous
	 * suffix of the session's turns; `baseLen` is the number of turns before
	 * that suffix, so each rebuild replaces exactly the running block. A
	 * rebuild replaces the trailing placeholder, so the still-generating
	 * marker targets the current placeholder id — the original note turn id
	 * goes stale after the first rebuild. Selecting another conversation (or
	 * a context reset) bumps the watch token: this watch stops polling and
	 * its `finally` leaves the panel flags to the newer owner.
	 */
	async function watchOrphanedTurn(
		convId: string,
		noteTurnId: number,
		baseLen: number
	): Promise<void> {
		const token = ++watchToken;
		// Id of the trailing streaming placeholder. Re-read after each rebuild
		// — a rebuild replaces the tail, so the original id goes stale.
		let placeholderId = noteTurnId;
		try {
			const outcome = await runCatchup(
				() => driver.latestTurn(convId),
				(ms) => new Promise((r) => setTimeout(r, ms)),
				{
					stop: () => token !== watchToken,
					// Progressive rebuild: while the turn runs, render the
					// checkpointed partial from server truth instead of waiting
					// for the settle.
					onTick: (summary) => {
						if (token !== watchToken) return;
						if (conversation?.id !== convId) return;
						const row: TurnRow = {
							id: summary.id,
							conversation_id: convId,
							idx: summary.idx,
							request_messages: summary.request_messages,
							response_messages: summary.response_messages,
							status: 'running',
							usage: { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 },
							finish_reason: null,
							error: null,
							turn_token: null,
							created_at: summary.created_at
						};
						const rebuilt = turnsFromRows([row]);
						// A cancel intent was already posted: the turn settles as
						// cancelled server-side, so the rebuild carries the cancelled
						// note — without this the progressive tick would wipe the note
						// the transport-break catch rendered, and the user would see
						// the turn keep "thinking" after pressing stop.
						const tailTurn = rebuilt[rebuilt.length - 1];
						if (sessionOf(convId).cancelIntent && tailTurn && tailTurn.kind === 'agent') {
							tailTurn.parts = appendTextPart(
								tailTurn.parts,
								`\n\n${m.assistant_cancelled_note()}`
							);
							tailTurn.streaming = false;
						}
						setTurns(convId, [...sessionOf(convId).turns.slice(0, baseLen), ...rebuilt]);
						const tail = rebuilt[rebuilt.length - 1];
						if (tail) placeholderId = tail.id;
					}
				}
			);
			// Superseded — a newer selection or a context reset owns the panel
			// now; this watch writes nothing.
			if (token !== watchToken) return;
			// The panel moved on without a new watch owner (context reset).
			if (conversation?.id !== convId) return;

			if (outcome.outcome === 'cancelled') return;
			if (outcome.outcome === 'settled') {
				try {
					const listed = await driver.listTurns(convId);
					setTurns(convId, turnsFromRows(listed));
				} catch {
					// Refetch failed — the note turn's current state stands; a
					// reopen of the conversation catches up through listTurns.
					attachStillGenerating(convId, placeholderId);
				}
			} else {
				// Timeout, or the status endpoint itself failed (offline, 5xx).
				attachStillGenerating(convId, placeholderId);
			}
		} catch {
			// The status endpoint itself failed (offline, 5xx) mid-poll. The
			// turn may still be running — the note turn keeps its partial state
			// plus the marker; a reopen of the conversation catches up.
			if (token !== watchToken) return;
			if (conversation?.id !== convId) return;
			attachStillGenerating(convId, placeholderId);
		} finally {
			// Only the owning watch releases the flags — a superseded one
			// would clobber the state of the selection that replaced it.
			if (token === watchToken) {
				// The watch is over, settled or not. The turn may still generate
				// server-side, but this surface has no stream to watch any more:
				// keep the still-generating note and hand the composer back. The
				// orphan lock would otherwise hold the input hostage with no way
				// out short of reopening the conversation — and reopening is what
				// discards a draft.
				if (conversation?.id === convId) {
					busy = false;
					orphanLocked = false;
				}
				// The server row still exists, so the session stays non-idle — a
				// send would 409. The drained-queue path is skipped for the same
				// reason: the turn did not settle, so nothing can run yet.
				const s = sessionOf(convId);
				s.streaming = false;
				s.turnToken = null;
				s.cancelIntent = false;
				sessionsVersion++;
				listVersion++;
			}
		}
	}

	/** Appends the still-generating marker to the agent turn carrying the
	 * orphaned turn's partial state, and stops its caret. */
	function attachStillGenerating(convId: string, turnId: number): void {
		const s = sessionOf(convId);
		s.turns = s.turns.map((t) =>
			t.id === turnId && t.kind === 'agent'
				? {
						...t,
						parts: appendTextPart(t.parts, `\n\n${m.assistant_still_generating()}`),
						streaming: false
					}
				: t
		);
		sessionsVersion++;
	}

	/** The composer entry point: a message for the selected conversation.
	 * While that conversation generates, the message queues (FIFO) and
	 * drains automatically when the turn settles — the user can keep typing
	 * and sending without waiting. The backend allows one running turn per
	 * conversation (409 on a second), so the queue is the only way a send
	 * during a turn can succeed later. When no conversation exists yet, one
	 * is created first and the message attaches to it. */
	async function handleSend(text: string) {
		if (unconfigured) return;
		// No conversation yet (the welcome state): create one and attach this
		// message to it instead of silently dropping the input.
		let conv = conversation;
		if (!conv) {
			conv = await createConversationAndSelect();
			if (!conv) return; // creation failed — error already surfaced
		}
		const s = sessionOf(conv.id);
		// The prompt is accepted (queued or streaming) — its draft is spent.
		clearAssistantDraft(conv.id);
		if (busy || s.streaming) {
			s.pending = [...s.pending, text];
			sessionsVersion++;
			return;
		}
		await runTurn(conv.id, text);
	}

	/** Runs one streamed turn on a conversation — the live half of the old
	 * `handleSend`. Assumes the conversation is idle; `handleSend` and the
	 * queue drain are the only callers, and both gate on the session state. */
	async function runTurn(convId: string, text: string): Promise<void> {
		const s = sessionOf(convId);

		error = null;
		s.cancelIntent = false;
		s.streaming = true;
		s.turns = [...s.turns, { id: ++turnSeq, kind: 'user', content: text }];
		const agentTurn: Turn = { id: ++turnSeq, kind: 'agent', parts: [], streaming: true };
		s.turns = [...s.turns, agentTurn];
		s.agentTurnId = agentTurn.id;
		s.parts = [];
		// Turns before the [user bubble, placeholder] pair appended above — the
		// suffix a catch-up tick replaces with server truth.
		s.baseLen = s.turns.length - 2;
		sessionsVersion++;
		if (conversation?.id === convId) {
			busy = true;
			currentTurnToken = null;
		}

		const ctxPrefix = pageContext?.() ?? '';
		const apiContent = ctxPrefix ? `${ctxPrefix}\n\n${text}` : text;

		// Set when the iterator ends WITHOUT a terminal SSE event — the fetch
		// body broke (refresh, network switch, provider mid-stream failure).
		// The turn may still be running server-side.
		let brokeWithoutTerminal = false;

		try {
			brokeWithoutTerminal = true; // flipped off by each terminal event
			for await (const ev of driver.streamAsk(convId, { content: apiContent })) {
				if (ev.event === 'meta') {
					s.turnToken = ev.turn_token;
					if (conversation?.id === convId) currentTurnToken = ev.turn_token;
				} else if (ev.event === 'chunk') {
					s.parts = applyChunkToParts(s.parts, ev.chunk);
					handleUiToolChunk(ev.chunk);
				} else if (ev.event === 'done') {
					brokeWithoutTerminal = false;
					s.streaming = false;
				} else if (ev.event === 'error') {
					brokeWithoutTerminal = false;
					s.parts = appendTextPart(
						s.parts,
						`\n\n${m.assistant_error_line({ message: ev.message })}`
					);
					s.streaming = false;
				} else if (ev.event === 'cancelled') {
					brokeWithoutTerminal = false;
					s.parts = appendTextPart(s.parts, `\n\n${m.assistant_cancelled_note()}`);
					s.streaming = false;
				}
				patchAgentTurn(convId);
			}
		} catch (err) {
			if (isAccessDenied(err)) {
				// The gate re-checks access per message — a mid-session disable
				// lands here. Drop the empty agent turn and show the denial state.
				accessDenied = true;
				error = null;
				brokeWithoutTerminal = false;
				s.streaming = false;
				s.turns = s.turns.filter(
					(t, i) => !(i === s.baseLen + 1 && t.kind === 'agent' && t.parts.length === 0)
				);
				sessionsVersion++;
				return;
			}
			if (s.cancelIntent) {
				// The stop action is already out and the stream body died before
				// the `cancelled` frame could arrive — a transport-level failure
				// after a cancel intent. The turn settles as cancelled server-side
				// (the broken-stream watch below rebuilds the thread from server
				// truth), so render the cancelled note, not the raw error.
				s.parts = appendTextPart(s.parts, `\n\n${m.assistant_cancelled_note()}`);
			} else {
				// A spent budget is expected and self-explanatory — show the
				// dedicated line instead of the bare status text. A request that
				// never reached the server (CORS block, network outage) gets the
				// origin hint.
				const message =
					err instanceof HttpAssistantError && err.status === 429
						? m.assistant_usage_limit_reached()
						: err instanceof AssistantNetworkError
							? m.assistant_network_unreachable()
							: (err as Error).message;
				s.parts = appendTextPart(s.parts, `\n\n${m.assistant_error_line({ message })}`);
			}
			s.streaming = false;
			patchAgentTurn(convId);
		} finally {
			// The fetch body broke mid-turn (refresh, network switch). The
			// backend keeps generating — watch the turn state and, once the
			// orphaned turn settles, rebuild the thread from server truth so
			// the user keeps the reply they would otherwise have lost. A normal
			// `done` / `error` / `cancelled` event means the exit path already
			// ran; no catch-up is needed. The session stays owned by the watch
			// until it ends: a send into this conversation would 409 anyway.
			if (brokeWithoutTerminal) {
				await watchOrphanedTurn(convId, s.agentTurnId, s.baseLen);
			} else {
				settleSession(convId);
			}
			listVersion++;
		}
	}

	async function handleCancel() {
		if (!currentTurnToken || !conversation) return;
		const s = sessionOf(conversation.id);
		// Record the intent before the POST: a transport-level stream failure
		// after this point renders the cancelled note — the turn settles as
		// cancelled server-side even when the frame never arrives.
		s.cancelIntent = true;
		// A deliberate stop also drops the queue: the user asked the agent to
		// stop working on this conversation, not to run the typed follow-ups.
		if (s.pending.length > 0) {
			s.pending = [];
			sessionsVersion++;
		}
		try {
			await driver.cancel(currentTurnToken);
		} catch {
			/* cancel signal may already be cleaned up — ignore */
		}
	}

	/** Executes UI-tool side effects on live chunks — navigation, delegated
	 * to the host through the `navigate` / `navigateWorkspace` props. */
	function handleUiToolChunk(chunk: StreamChunk): void {
		if (isNavigateChunk(chunk)) {
			const args = parseGoToPage(chunk.arguments);
			if (args && navigate) navigate(args);
			return;
		}
		if (isWorkspaceNavigateChunk(chunk)) {
			const target = parseNavigateTarget(chunk.arguments);
			if (target && navigateWorkspace) navigateWorkspace(target);
		}
	}

	// ── Conversation rail width (user-resizable) ────────────────────────────
	//
	// The right edge of the rail is a drag handle. The width lives in the
	// two-way `railWidth` prop, so the host decides whether it persists.
	let railDragging = $state(false);

	function onRailDragStart(e: PointerEvent) {
		railDragging = true;
		(e.currentTarget as HTMLElement).setPointerCapture(e.pointerId);
		// Floating shells also drag from their header — keep the pointer for
		// ourselves so the window never moves with the rail.
		e.stopPropagation();
	}

	function onRailDragMove(e: PointerEvent) {
		if (!railDragging) return;
		// The rail grows to the right; its width = pointer x - rail left edge.
		const railEl = (e.currentTarget as HTMLElement).parentElement;
		if (!railEl) return;
		const rect = railEl.getBoundingClientRect();
		const next = e.clientX - rect.left;
		railWidth = Math.max(RAIL_WIDTH_MIN, Math.min(RAIL_WIDTH_MAX, next));
	}

	function onRailDragEnd(e: PointerEvent) {
		if (!railDragging) return;
		railDragging = false;
		(e.currentTarget as HTMLElement).releasePointerCapture(e.pointerId);
	}
</script>

<div class="chat-panel" class:rail-dragging={railDragging}>
	{#if error}
		<div class="banner">
			<span>{error}</span>
			<button class="dismiss" onclick={() => (error = null)}>{m.assistant_dismiss()}</button>
		</div>
	{/if}

	<div class="panel-body">
		{#if convCollapsed}
			<!-- Collapsed rail: thin always-visible edge so the user can re-expand. -->
			<button
				class="rail-expand-edge"
				type="button"
				onclick={() => (convCollapsed = false)}
				aria-label={m.assistant_conversations_show()}
				aria-pressed={false}
				title={m.assistant_conversations_show()}
			>
				<Icon name="panel-left-open" size={14} strokeWidth={1.9} />
			</button>
		{:else}
			<div class="conv-rail" style:width="{railWidth}px">
				<ConversationList
					{driver}
					context={{ ...context }}
					pageSize={30}
					reloadKey={listVersion}
					selectedId={conversation?.id}
					activeId={busy ? (conversation?.id ?? undefined) : undefined}
					newDisabled={unconfigured}
					onselect={handleSelect}
					onnew={handleNew}
					oncollapse={() => (convCollapsed = true)}
				/>
				<!-- Resize handle on the rail's right edge. stopPropagation on
				  pointerdown so a floating host's drag handler never also engages. -->
				<div
					class="rail-resizer"
					role="separator"
					aria-orientation="vertical"
					aria-label={m.assistant_rail_resize_aria()}
					onpointerdown={onRailDragStart}
					onpointermove={onRailDragMove}
					onpointerup={onRailDragEnd}
					onpointercancel={onRailDragEnd}
				></div>
			</div>
		{/if}

		<div class="chat-shell">
			<ChatScroll>
				<div class="thread-inner" class:fill={!conversation && !unconfigured && !accessDenied}>
					<div class="thread-col" class:fill={!conversation && !unconfigured && !accessDenied}>
						{#if accessDenied}
							<div class="denied" role="alert">
								<p class="denied-title">{m.assistant_access_denied_title()}</p>
								<p class="denied-body">{m.assistant_access_denied_body()}</p>
							</div>
						{:else if !conversation}
							{#if unconfigured}
								<div class="empty-hint">
									<p>{m.assistant_not_configured()}</p>
									<button
										class="new-conv-btn"
										onclick={handleNew}
										disabled={true}
										title={m.assistant_not_configured()}
									>
										<Icon name="message-square-plus" size={14} strokeWidth={1.9} />
										{m.assistant_new_conversation()}
									</button>
								</div>
							{:else}
								<AssistantWelcome
									subtitle={welcomeSubtitle}
									examples={welcomeExamples}
									onpick={(text) => {
										inputText = text;
										composer?.focus();
									}}
								>
									{#snippet recent()}
										<WelcomeRecentChats {driver} {context} onselect={handleSelect} />
									{/snippet}
								</AssistantWelcome>
							{/if}
						{:else}
							<ChatThread {daymark}>
								{#if turns.length === 0}
									<div class="empty-hint">{m.assistant_thread_empty()}</div>
								{/if}
								{#each turns as t (t.id)}
									{#if t.kind === 'user'}
										<ChatBubble role="user" content={t.content} />
									{:else}
										<ChatTurnPanel
											name={agentName}
											tag={agentTag}
											parts={t.parts}
											streaming={t.streaming}
											streamActive={t.streaming}
										/>
									{/if}
								{/each}
								{#each pendingMessages as pending, i (i)}
									<ChatBubble role="user" content={pending} pending />
								{/each}
							</ChatThread>
						{/if}
					</div>
				</div>
			</ChatScroll>
			{#if !accessDenied}
				<div class="composer-bar">
					{#if usage && usage.budget !== null}
						<UsageMeter
							used={usage.total}
							estimated={usage.estimated_total ?? 0}
							budget={usage.budget}
							windowDays={usage.window_days}
						/>
					{/if}
					{#if contextHint}
						<div class="context-chip">
							<Icon name="map-pin" size={12} strokeWidth={1.9} />
							<span>{contextHint}</span>
						</div>
					{/if}
					<ChatInput
						bind:this={composer}
						bind:value={inputText}
						{placeholder}
						{busy}
						queueCount={pendingMessages.length}
						disabled={unconfigured || orphanLocked}
						onsend={handleSend}
						onstop={handleCancel}
					/>
				</div>
			{/if}
		</div>
	</div>
</div>

<style>
	.chat-panel {
		flex: 1;
		display: flex;
		flex-direction: column;
		min-height: 0;
		min-width: 0;
		overflow: hidden;
	}

	.chat-panel.rail-dragging {
		user-select: none;
		cursor: col-resize;
	}

	.banner {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 8px;
		padding: 6px 12px;
		background: var(--facet-danger-weak, #fde8e8);
		color: var(--facet-danger, #c0392b);
		font-size: 12px;
		flex-shrink: 0;
	}

	.dismiss {
		border: 1px solid currentColor;
		background: transparent;
		color: inherit;
		border-radius: 4px;
		padding: 2px 8px;
		font-size: 11px;
		cursor: pointer;
		white-space: nowrap;
	}

	.panel-body {
		flex: 1;
		display: flex;
		min-height: 0;
		overflow: hidden;
	}

	.conv-rail {
		position: relative;
		flex-shrink: 0;
		min-height: 0;
		border-right: 1px solid var(--facet-border);
		overflow: hidden;
	}

	.chat-shell {
		flex: 1;
		display: flex;
		flex-direction: column;
		min-width: 0;
		min-height: 0;
	}

	.thread-inner {
		padding: 14px;
	}

	/* Empty state: let the welcome fill the scroll area so it centers. */
	.thread-inner.fill {
		min-height: 100%;
		display: flex;
		flex-direction: column;
	}

	/* Constrain the conversation body so bubbles/code don't stretch edge to
	   edge on wide surfaces. Centered with auto margins. */
	.thread-col {
		max-width: 900px;
		margin: 0 auto;
		width: 100%;
		min-width: 0;
	}

	.thread-col.fill {
		flex: 1;
		display: flex;
		flex-direction: column;
	}

	.empty-hint {
		color: var(--facet-text-3);
		font-size: 12.5px;
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 10px;
	}

	.new-conv-btn {
		display: inline-flex;
		align-items: center;
		gap: 6px;
		padding: 6px 11px;
		border: 1px solid var(--facet-border);
		border-radius: var(--facet-r-sm);
		background: var(--facet-surface);
		color: var(--facet-text-2);
		font-size: 12px;
		cursor: pointer;
		transition:
			border-color 0.12s ease,
			color 0.12s ease;
	}

	.new-conv-btn:hover:not(:disabled) {
		border-color: var(--facet-accent);
		color: var(--facet-text);
	}

	.new-conv-btn:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	.denied {
		display: flex;
		flex-direction: column;
		gap: 6px;
		padding: 16px;
		border: 1px solid var(--facet-border);
		border-radius: var(--facet-r);
		background: var(--facet-surface-2);
	}

	.denied-title {
		margin: 0;
		font-size: 13px;
		font-weight: 600;
		color: var(--facet-text);
	}

	.denied-body {
		margin: 0;
		font-size: 12.5px;
		line-height: 1.5;
		color: var(--facet-text-3);
	}

	.composer-bar {
		padding: 8px 12px 12px;
		border-top: 1px solid var(--facet-border);
		display: flex;
		flex-direction: column;
		gap: 6px;
	}

	/* Space the usage meter from the input below (the child owns its own styles). */
	.composer-bar :global(.usage-meter) {
		margin-bottom: 6px;
	}

	.context-chip {
		display: inline-flex;
		align-items: center;
		gap: 5px;
		font-family: var(--facet-font-mono);
		font-size: 10px;
		color: var(--facet-text-3);
		background: var(--facet-sunken);
		padding: 3px 8px;
		border-radius: var(--facet-r-pill);
		width: fit-content;
		max-width: 100%;
		overflow: hidden;
	}

	.context-chip span {
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	/* ── Conversation rail: resize handle ────────────────────────────────── */
	.rail-resizer {
		position: absolute;
		top: 0;
		right: 0;
		width: 6px;
		height: 100%;
		cursor: col-resize;
		z-index: 2;
		/* Invisible until hover/focus so it doesn't clutter the rail border. */
		background: transparent;
		transition: background 0.12s ease;
	}
	.rail-resizer:hover,
	.rail-resizer:active,
	.rail-resizer:focus-visible {
		background: var(--facet-accent-weak);
	}
	.rail-resizer:focus-visible {
		outline: 2px solid var(--facet-accent);
		outline-offset: -2px;
	}

	/* Collapsed rail: a thin always-visible edge holding the expand button, so
	   the user can re-open the conversation list after collapsing it. */
	.rail-expand-edge {
		display: grid;
		place-items: center;
		width: 22px;
		flex-shrink: 0;
		min-height: 0;
		border-right: 1px solid var(--facet-border);
		background: var(--facet-surface-2, var(--facet-surface));
		color: var(--facet-text-3);
		cursor: pointer;
		padding: 0;
		border-top: none;
		border-bottom: none;
		border-left: none;
		transition:
			background 0.12s ease,
			color 0.12s ease;
	}
	.rail-expand-edge:hover {
		background: var(--facet-accent-weak);
		color: var(--facet-accent-ink);
	}
	.rail-expand-edge:focus-visible {
		outline: 2px solid var(--facet-accent);
		outline-offset: -2px;
	}
</style>
