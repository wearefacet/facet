// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import { frenchMessages } from './messages.fr.js';

/**
 * UI copy for the chat package. English is the default. A host can select
 * the `locale` and pass message overrides through the `messages` option.
 *
 * The main application localises its assistant through paraglide; the
 * package keeps its own catalog so no i18n toolchain crosses the package
 * boundary. The `language` option on the elements is unrelated — it feeds
 * the backend's `## Language` prompt block, not this copy.
 *
 * Keys mirror the main application's message names where the copy is the
 * same, so a localisation pass can diff against `messages/en.json`.
 */

// ── Window chrome ─────────────────────────────────────────────────────────

export function assistant_title(): string {
	return 'Assistant';
}

export function assistant_open_aria(): string {
	return 'Open assistant';
}

export function assistant_close_aria(): string {
	return 'Close assistant';
}

export function assistant_collapse(): string {
	return 'Collapse';
}

export function assistant_collapse_aria(): string {
	return 'Collapse assistant';
}

export function assistant_expand(): string {
	return 'Expand';
}

export function assistant_expand_aria(): string {
	return 'Expand assistant';
}

export function assistant_maximize(): string {
	return 'Maximize';
}

export function assistant_maximize_aria(): string {
	return 'Maximize assistant';
}

export function assistant_restore(): string {
	return 'Restore';
}

export function assistant_restore_aria(): string {
	return 'Restore assistant';
}

export function assistant_resize_aria(): string {
	return 'Resize assistant';
}

export function assistant_resize_width_aria(): string {
	return 'Resize assistant width';
}

export function assistant_resize_height_aria(): string {
	return 'Resize assistant height';
}

export function assistant_window_controls_aria(): string {
	return 'Assistant window controls';
}

export function assistant_render_error(): string {
	return 'Something went wrong in the assistant panel.';
}

export function assistant_render_retry(): string {
	return 'Retry';
}

// ── Conversation rail ─────────────────────────────────────────────────────

export function assistant_conversations_title(): string {
	return 'Conversations';
}

export function assistant_conversations_new(): string {
	return '+ New';
}

export function assistant_conversations_show(): string {
	return 'Show conversations';
}

export function assistant_conversations_hide(): string {
	return 'Hide conversations';
}

export function assistant_conversations_show_archived(): string {
	return 'Show archived conversations';
}

export function assistant_conversations_empty(): string {
	return 'No conversations yet.';
}

export function assistant_conversations_archived_empty(): string {
	return 'No archived conversations.';
}

export function assistant_conversations_archive(): string {
	return 'Archive conversation';
}

export function assistant_conversations_unarchive(): string {
	return 'Unarchive conversation';
}

export function assistant_conversations_loading_more(): string {
	return 'Loading more…';
}

export function assistant_conversations_end(): string {
	return 'No more conversations';
}

export function assistant_conversations_rename_title(): string {
	return 'Rename conversation';
}

export function assistant_conversations_rename_helper(): string {
	return 'The name shows in the conversation list. An empty name restores the automatic title on the next message.';
}

export function assistant_conversations_rename_confirm(): string {
	return 'Rename';
}

export function assistant_conversations_rename_label(): string {
	return 'Conversation name';
}

export function assistant_conversations_running(): string {
	return 'Generating a reply…';
}

export function assistant_conversation_excerpt(params: { kind: string }): string {
	return `${params.kind} conversation`;
}

export function assistant_conversation_fallback(): string {
	return 'Conversation';
}

export function assistant_rail_resize_aria(): string {
	return 'Resize conversation list';
}

// ── Thread ────────────────────────────────────────────────────────────────

export function assistant_empty_hint(): string {
	return 'Pick a conversation on the left, or start a new one.';
}

export function assistant_thread_empty(): string {
	return 'Send a message to start this conversation.';
}

export function assistant_new_conversation(): string {
	return 'New conversation';
}

export function assistant_thinking(): string {
	return 'Thinking…';
}

export function assistant_thought_label(): string {
	return 'Thought';
}

export function assistant_copy_answer(): string {
	return 'Copy answer';
}

export function assistant_copy_thought(): string {
	return 'Copy thought';
}

export function assistant_tag_schema(): string {
	return 'schema agent';
}

export function assistant_documents_error(): string {
	return 'Documents could not be shown.';
}

export function assistant_part_unsupported(): string {
	return 'This content cannot be displayed here.';
}

// ── Tool calls ────────────────────────────────────────────────────────────

export function assistant_tool_running(): string {
	return 'Working…';
}

export function assistant_tool_ok(): string {
	return 'Done';
}

export function assistant_tool_error(): string {
	return 'Failed';
}

export function assistant_tool_working(): string {
	return 'Action in progress…';
}

export function assistant_tool_issue_singular(params: { count: number }): string {
	return `${params.count} issue`;
}

export function assistant_tool_issue_plural(params: { count: number }): string {
	return `${params.count} issues`;
}

export function assistant_tool_count_singular(params: { count: number }): string {
	return `${params.count} result`;
}

export function assistant_tool_count_plural(params: { count: number }): string {
	return `${params.count} results`;
}

export function assistant_tool_changes_singular(params: { count: number }): string {
	return `${params.count} change`;
}

export function assistant_tool_changes_plural(params: { count: number }): string {
	return `${params.count} changes`;
}

export function assistant_tool_check_found_issues(): string {
	return 'found something to fix';
}

export function assistant_tool_check_clean(): string {
	return 'no issues found';
}

export function assistant_tool_fallback(params: { tool: string }): string {
	return `Used ${params.tool}`;
}

export function assistant_tool_list_domains(): string {
	return 'Listed the domains';
}

export function assistant_tool_list_doctypes(): string {
	return 'Listed the document types';
}

export function assistant_tool_get_schema(): string {
	return 'Read the document type schema';
}

export function assistant_tool_whoami(): string {
	return 'Checked your access';
}

export function assistant_tool_get_doctype(): string {
	return 'Opened a document type';
}

export function assistant_tool_get_domain(): string {
	return 'Opened a domain';
}

export function assistant_tool_list_documents(): string {
	return 'Listed documents';
}

export function assistant_tool_get_document(): string {
	return 'Opened a document';
}

export function assistant_tool_list_document_views(): string {
	return 'Listed the views';
}

export function assistant_tool_get_document_view(): string {
	return 'Opened a view';
}

export function assistant_tool_list_collection_views(): string {
	return 'Listed the collection views';
}

export function assistant_tool_get_collection_view(): string {
	return 'Opened a collection view';
}

export function assistant_tool_check_doctype(): string {
	return 'Checked the document type';
}

export function assistant_tool_check_domain(): string {
	return 'Checked the setup';
}

export function assistant_tool_read_skill(): string {
	return 'Read the guidance';
}

export function assistant_tool_create_doctype(): string {
	return 'Created a document type';
}

export function assistant_tool_update_doctype(): string {
	return 'Updated the document type';
}

export function assistant_tool_delete_doctype(): string {
	return 'Deleted the document type';
}

export function assistant_tool_create_document_view(): string {
	return 'Created a view';
}

export function assistant_tool_update_document_view(): string {
	return 'Updated a view';
}

export function assistant_tool_delete_document_view(): string {
	return 'Deleted a view';
}

export function assistant_tool_create_collection_view(): string {
	return 'Created a collection view';
}

export function assistant_tool_update_collection_view(): string {
	return 'Updated a collection view';
}

export function assistant_tool_delete_collection_view(): string {
	return 'Deleted a collection view';
}

export function assistant_tool_create_document(): string {
	return 'Created a document';
}

export function assistant_tool_update_document(): string {
	return 'Updated a document';
}

export function assistant_tool_delete_document(): string {
	return 'Deleted a document';
}

export function assistant_tool_aggregate_documents(): string {
	return 'Calculated a document total';
}

export function assistant_tool_resolve_refs(): string {
	return 'Resolved the references';
}

export function assistant_tool_search_documents(): string {
	return 'Searched the documents';
}

export function assistant_tool_call_action(): string {
	return 'Ran an action on a document';
}

export function assistant_tool_batch(): string {
	return 'Applied the changes';
}

export function assistant_tool_create_sidecar(): string {
	return 'Added a related record';
}

export function assistant_tool_list_sidecars(): string {
	return 'Listed the related records';
}

export function assistant_tool_list_mutations(): string {
	return 'Checked the change history';
}

export function assistant_tool_get_links(): string {
	return 'Checked the document links';
}

export function assistant_tool_get_backrefs(): string {
	return 'Checked the references to a document';
}

export function assistant_tool_request_artifact_upload(): string {
	return 'Prepared a file upload';
}

export function assistant_tool_get_artifact(): string {
	return 'Prepared a file link';
}

export function assistant_tool_list_artifact_refs(): string {
	return 'Checked the file references';
}

export function assistant_tool_go_to_page(): string {
	return 'Opened a builder page';
}

export function assistant_tool_navigate(): string {
	return 'Opened a page in the app';
}

export function assistant_tool_navigate_collection(): string {
	return 'Opened a collection';
}

export function assistant_tool_show_documents(): string {
	return 'Showed the documents';
}

export function assistant_tool_preview_view(): string {
	return 'Previewed a view';
}

export function assistant_tool_page_overview(): string {
	return 'Overview';
}

export function assistant_tool_page_doctypes(): string {
	return 'Document types';
}

export function assistant_tool_page_check(): string {
	return 'Check';
}

export function assistant_tool_page_grants(): string {
	return 'Grants';
}

export function assistant_tool_page_doctype(): string {
	return 'Document type';
}

export function assistant_tool_page_preview(): string {
	return 'Preview';
}

// ── Composer ──────────────────────────────────────────────────────────────

export function assistant_input_placeholder(): string {
	return 'Type a message…';
}

export function assistant_input_thinking(): string {
	return 'Agent is thinking…';
}

export function assistant_send_title(): string {
	return 'Send (Enter)';
}

export function assistant_send_aria(): string {
	return 'Send message';
}

export function assistant_stop_title(): string {
	return 'Stop';
}

export function assistant_stop_aria(): string {
	return 'Stop generating';
}

export function assistant_input_queued(params: { count: number }): string {
	return `${params.count} message(s) queued — sent when the agent finishes.`;
}

export function assistant_input_hint(): string {
	return 'Shift + Enter for a new line';
}

// ── Usage meter ───────────────────────────────────────────────────────────

export function assistant_usage_meter(params: { percent: number; days: number }): string {
	return `${params.percent}% of the ${params.days}-day budget used`;
}

export function assistant_usage_meter_estimated(params: { percent: number }): string {
	return `about ${params.percent}% of that is an estimate, not a reported count`;
}

// ── Welcome ───────────────────────────────────────────────────────────────

export function assistant_welcome_title(): string {
	return 'What can I do for you?';
}

export function assistant_welcome_art_aria(): string {
	return 'Assistant illustration';
}

export function assistant_welcome_examples_label(): string {
	return 'For example';
}

export function assistant_welcome_recent_label(): string {
	return 'Recent conversations';
}

export function assistant_welcome_subtitle(): string {
	return 'I can find and update your documents, run actions, compute totals, and take you anywhere. I only see what your role can see.';
}

export function assistant_welcome_example_access(): string {
	return 'What data can I access?';
}

export function assistant_welcome_example_types(): string {
	return 'What document types exist?';
}

export function assistant_welcome_example_recent(): string {
	return 'Find the documents I updated last week';
}

export function assistant_welcome_example_changes(): string {
	return 'Summarize what changed recently';
}

export function assistant_not_configured(): string {
	return 'This project has no AI assistant configured. An administrator can add one in System settings.';
}

// ── Error / streaming notices ─────────────────────────────────────────────

export function assistant_error_line(params: { message: string }): string {
	return `> Error: ${params.message}`;
}

export function assistant_turn_failed(): string {
	return 'The turn failed.';
}

export function assistant_cancelled_note(): string {
	return '> Cancelled.';
}

export function assistant_still_generating(): string {
	return '> Still generating. Reopen the chat to catch up.';
}

export function assistant_usage_limit_reached(): string {
	return 'You have used your full assistant token budget for this 30-day window. Ask an administrator to raise the budget, or wait for older usage to leave the window.';
}

export function assistant_network_unreachable(): string {
	return "The assistant API could not be reached. If this assistant is embedded on a different origin, add that origin to the app's allowed_origins.";
}

export function assistant_turns_load_failed(params: { message: string }): string {
	return `Failed to load turns: ${params.message}`;
}

export function assistant_conversation_create_failed(params: { message: string }): string {
	return `Failed to create conversation: ${params.message}`;
}

export function assistant_dismiss(): string {
	return 'Dismiss';
}

// ── Empty states ──────────────────────────────────────────────────────────

export function assistant_access_denied_title(): string {
	return 'Assistant unavailable';
}

export function assistant_access_denied_body(): string {
	return 'The assistant is not enabled for this app, or your role does not include assistant access.';
}

// ── Registry-tool surfaces (data-only renderers) ──────────────────────────

export function assistant_rows_matches(params: { count: number }): string {
	return `${params.count} matches`;
}

export function assistant_stats_rows(params: { count: number }): string {
	return `${params.count} rows`;
}

// ── Mermaid ───────────────────────────────────────────────────────────────

export function assistant_mermaid_pending(): string {
	return 'mermaid…';
}

export function assistant_mermaid_rendering(): string {
	return 'rendering…';
}

export function assistant_mermaid_invalid(): string {
	return 'mermaid: invalid diagram';
}

// ── Copy ──────────────────────────────────────────────────────────────────

export function common_copy(): string {
	return 'Copy';
}

export function common_copied(): string {
	return 'Copied';
}

export function common_close(): string {
	return 'Close';
}

// ── Relative time ─────────────────────────────────────────────────────────

export function common_time_now(): string {
	return 'now';
}

export function common_time_just_now(): string {
	return 'just now';
}

export function common_time_in(params: { value: number; unit: string }): string {
	return `in ${params.value}${params.unit}`;
}

export function common_time_ago(params: { value: number; unit: string }): string {
	return `${params.value}${params.unit} ago`;
}

/** The complete English catalog. Keep every message function in this object. */
export const englishMessages = {
	assistant_title,
	assistant_open_aria,
	assistant_close_aria,
	assistant_collapse,
	assistant_collapse_aria,
	assistant_expand,
	assistant_expand_aria,
	assistant_maximize,
	assistant_maximize_aria,
	assistant_restore,
	assistant_restore_aria,
	assistant_resize_aria,
	assistant_resize_width_aria,
	assistant_resize_height_aria,
	assistant_window_controls_aria,
	assistant_render_error,
	assistant_render_retry,
	assistant_conversations_title,
	assistant_conversations_new,
	assistant_conversations_show,
	assistant_conversations_hide,
	assistant_conversations_show_archived,
	assistant_conversations_empty,
	assistant_conversations_archived_empty,
	assistant_conversations_archive,
	assistant_conversations_unarchive,
	assistant_conversations_loading_more,
	assistant_conversations_end,
	assistant_conversations_rename_title,
	assistant_conversations_rename_helper,
	assistant_conversations_rename_confirm,
	assistant_conversations_rename_label,
	assistant_conversations_running,
	assistant_conversation_excerpt,
	assistant_conversation_fallback,
	assistant_rail_resize_aria,
	assistant_empty_hint,
	assistant_thread_empty,
	assistant_new_conversation,
	assistant_thinking,
	assistant_thought_label,
	assistant_copy_answer,
	assistant_copy_thought,
	assistant_tag_schema,
	assistant_documents_error,
	assistant_part_unsupported,
	assistant_tool_running,
	assistant_tool_ok,
	assistant_tool_error,
	assistant_tool_working,
	assistant_tool_issue_singular,
	assistant_tool_issue_plural,
	assistant_tool_count_singular,
	assistant_tool_count_plural,
	assistant_tool_changes_singular,
	assistant_tool_changes_plural,
	assistant_tool_check_found_issues,
	assistant_tool_check_clean,
	assistant_tool_fallback,
	assistant_tool_list_domains,
	assistant_tool_list_doctypes,
	assistant_tool_get_schema,
	assistant_tool_whoami,
	assistant_tool_get_doctype,
	assistant_tool_get_domain,
	assistant_tool_list_documents,
	assistant_tool_get_document,
	assistant_tool_list_document_views,
	assistant_tool_get_document_view,
	assistant_tool_list_collection_views,
	assistant_tool_get_collection_view,
	assistant_tool_check_doctype,
	assistant_tool_check_domain,
	assistant_tool_read_skill,
	assistant_tool_create_doctype,
	assistant_tool_update_doctype,
	assistant_tool_delete_doctype,
	assistant_tool_create_document_view,
	assistant_tool_update_document_view,
	assistant_tool_delete_document_view,
	assistant_tool_create_collection_view,
	assistant_tool_update_collection_view,
	assistant_tool_delete_collection_view,
	assistant_tool_create_document,
	assistant_tool_update_document,
	assistant_tool_delete_document,
	assistant_tool_aggregate_documents,
	assistant_tool_resolve_refs,
	assistant_tool_search_documents,
	assistant_tool_call_action,
	assistant_tool_batch,
	assistant_tool_create_sidecar,
	assistant_tool_list_sidecars,
	assistant_tool_list_mutations,
	assistant_tool_get_links,
	assistant_tool_get_backrefs,
	assistant_tool_request_artifact_upload,
	assistant_tool_get_artifact,
	assistant_tool_list_artifact_refs,
	assistant_tool_go_to_page,
	assistant_tool_navigate,
	assistant_tool_navigate_collection,
	assistant_tool_show_documents,
	assistant_tool_preview_view,
	assistant_tool_page_overview,
	assistant_tool_page_doctypes,
	assistant_tool_page_check,
	assistant_tool_page_grants,
	assistant_tool_page_doctype,
	assistant_tool_page_preview,
	assistant_input_placeholder,
	assistant_input_thinking,
	assistant_send_title,
	assistant_send_aria,
	assistant_stop_title,
	assistant_stop_aria,
	assistant_input_queued,
	assistant_input_hint,
	assistant_usage_meter,
	assistant_usage_meter_estimated,
	assistant_error_line,
	assistant_turn_failed,
	assistant_cancelled_note,
	assistant_still_generating,
	assistant_usage_limit_reached,
	assistant_network_unreachable,
	assistant_turns_load_failed,
	assistant_conversation_create_failed,
	assistant_dismiss,
	assistant_access_denied_title,
	assistant_access_denied_body,
	assistant_welcome_title,
	assistant_welcome_art_aria,
	assistant_welcome_examples_label,
	assistant_welcome_recent_label,
	assistant_welcome_subtitle,
	assistant_welcome_example_access,
	assistant_welcome_example_types,
	assistant_welcome_example_recent,
	assistant_welcome_example_changes,
	assistant_not_configured,
	assistant_rows_matches,
	assistant_stats_rows,
	assistant_mermaid_pending,
	assistant_mermaid_rendering,
	assistant_mermaid_invalid,
	common_copy,
	common_copied,
	common_close,
	common_time_now,
	common_time_just_now,
	common_time_in,
	common_time_ago
} as const;

export type ChatMessages = typeof englishMessages;
export type ChatMessagesOverrides = Partial<ChatMessages>;
export type ChatLocale = 'en' | 'fr';

/** Resolve one mount's catalog. Overrides win over the selected locale. */
export function createChatMessages(
	overrides?: ChatMessagesOverrides,
	locale: ChatLocale = 'en'
): ChatMessages {
	const catalog = locale === 'fr' ? frenchMessages : englishMessages;
	return { ...catalog, ...overrides };
}
