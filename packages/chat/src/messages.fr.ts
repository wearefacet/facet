// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Amplitude Solutions Ltd

import type { ChatMessages } from './messages.js';

const TIME_UNITS: Record<string, string> = {
	s: 's',
	m: 'min',
	h: 'h',
	d: 'j',
	mo: 'mois',
	y: 'an'
};

function timeUnit(unit: string): string {
	return TIME_UNITS[unit] ?? unit;
}

/** Complete French UI copy. Message overrides still win over this catalog. */
export const frenchMessages: ChatMessages = {
	assistant_title: () => 'Assistant',
	assistant_open_aria: () => "Ouvrir l'assistant",
	assistant_close_aria: () => "Fermer l'assistant",
	assistant_collapse: () => 'Réduire',
	assistant_collapse_aria: () => "Réduire l'assistant",
	assistant_expand: () => 'Développer',
	assistant_expand_aria: () => "Développer l'assistant",
	assistant_maximize: () => 'Agrandir',
	assistant_maximize_aria: () => "Agrandir l'assistant",
	assistant_restore: () => 'Restaurer',
	assistant_restore_aria: () => "Restaurer l'assistant",
	assistant_resize_aria: () => "Redimensionner l'assistant",
	assistant_resize_width_aria: () => "Redimensionner la largeur de l'assistant",
	assistant_resize_height_aria: () => "Redimensionner la hauteur de l'assistant",
	assistant_window_controls_aria: () => "Commandes de la fenêtre de l'assistant",
	assistant_render_error: () => "Une erreur s'est produite dans le panneau de l'assistant.",
	assistant_render_retry: () => 'Réessayer',
	assistant_conversations_title: () => 'Conversations',
	assistant_conversations_new: () => '+ Nouvelle',
	assistant_conversations_show: () => 'Afficher les conversations',
	assistant_conversations_hide: () => 'Masquer les conversations',
	assistant_conversations_show_archived: () => 'Afficher les conversations archivées',
	assistant_conversations_empty: () => "Aucune conversation pour l'instant.",
	assistant_conversations_archived_empty: () => 'Aucune conversation archivée.',
	assistant_conversations_archive: () => 'Archiver la conversation',
	assistant_conversations_unarchive: () => 'Désarchiver la conversation',
	assistant_conversations_loading_more: () => 'Chargement…',
	assistant_conversations_end: () => 'Aucune autre conversation',
	assistant_conversation_excerpt: ({ kind }) => `Conversation ${kind}`,
	assistant_conversation_fallback: () => 'Conversation',
	assistant_rail_resize_aria: () => 'Redimensionner la liste des conversations',
	assistant_empty_hint: () =>
		'Sélectionnez une conversation à gauche, ou démarrez-en une nouvelle.',
	assistant_thread_empty: () => 'Envoyez un message pour démarrer cette conversation.',
	assistant_new_conversation: () => 'Nouvelle conversation',
	assistant_thinking: () => 'Réflexion…',
	assistant_thought_label: () => 'Réflexion',
	assistant_copy_answer: () => 'Copier la réponse',
	assistant_copy_thought: () => 'Copier la réflexion',
	assistant_tag_schema: () => 'agent de schéma',
	assistant_documents_error: () => "Les documents n'ont pas pu être affichés.",
	assistant_part_unsupported: () => 'Ce contenu ne peut pas être affiché ici.',
	assistant_tool_running: () => 'En cours…',
	assistant_tool_ok: () => 'Terminé',
	assistant_tool_error: () => 'Échec',
	assistant_input_placeholder: () => 'Saisissez un message…',
	assistant_input_thinking: () => "L'agent réfléchit…",
	assistant_send_title: () => 'Envoyer (Entrée)',
	assistant_send_aria: () => 'Envoyer le message',
	assistant_stop_title: () => 'Arrêter',
	assistant_stop_aria: () => 'Arrêter la génération',
	assistant_usage_meter: ({ percent, days }) => `${percent} % du budget sur ${days} jours utilisé`,
	assistant_error_line: ({ message }) => `> Erreur : ${message}`,
	assistant_turn_failed: () => 'Le tour a échoué.',
	assistant_cancelled_note: () => '> Annulé.',
	assistant_still_generating: () =>
		'> Génération toujours en cours. Attendez la réponse, ou ouvrez une autre conversation.',
	assistant_usage_limit_reached: () =>
		"Vous avez utilisé la totalité de votre budget de jetons d'assistant pour cette fenêtre de 30 jours. Demandez à un administrateur d'augmenter le budget, ou attendez que l'ancienne consommation sorte de la fenêtre.",
	assistant_network_unreachable: () =>
		"L'API de l'assistant est injoignable. Si cet assistant est intégré depuis une autre origine, ajoutez cette origine à la liste allowed_origins de l'app.",
	assistant_turns_load_failed: ({ message }) => `Échec du chargement des tours : ${message}`,
	assistant_conversation_create_failed: ({ message }) =>
		`Échec de la création de la conversation : ${message}`,
	assistant_dismiss: () => 'Ignorer',
	assistant_access_denied_title: () => 'Assistant indisponible',
	assistant_access_denied_body: () =>
		"L'assistant n'est pas activé pour cette app, ou votre rôle n'inclut pas l'accès à l'assistant.",
	assistant_rows_matches: ({ count }) => `${count} résultat(s)`,
	assistant_stats_rows: ({ count }) => `${count} ligne(s)`,
	assistant_mermaid_pending: () => 'mermaid…',
	assistant_mermaid_rendering: () => 'rendu…',
	assistant_mermaid_invalid: () => 'mermaid : diagramme invalide',
	common_copy: () => 'Copier',
	common_copied: () => 'Copié',
	common_close: () => 'Fermer',
	common_time_now: () => 'maintenant',
	common_time_just_now: () => "à l'instant",
	common_time_in: ({ value, unit }) => `dans ${value} ${timeUnit(unit)}`,
	common_time_ago: ({ value, unit }) => `il y a ${value} ${timeUnit(unit)}`
};
