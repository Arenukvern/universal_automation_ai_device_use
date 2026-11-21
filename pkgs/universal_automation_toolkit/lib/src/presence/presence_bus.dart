/// The event plane (ADR 0010): who is acting on which surface, right now.
///
/// Tiny structured records only — agentId, surface, pointer, last receipt,
/// timestamp. Never frame bytes: the lens texture plane carries pixels,
/// this carries intent. v1 transport is the `automation_presence` MCP
/// poll verb; cadence-driven upgrades (push) stay a later decision.
///
/// Collisions are SOFT in v1: overlapping agents on one surface produce
/// warnings in receipts, never refusals. Hard claims belong to the
/// harness's claim discipline, not to pixels.
library;

/// One agent's last-known position and activity on a surface. Mutable by
/// design: the bus updates records in place (same identity, newer state).
final class PresenceRecord {
  /// Creates a presence record.
  PresenceRecord({
    required this.agentId,
    required this.surface,
    this.pointerX,
    this.pointerY,
    this.lastVerb,
    this.lastReceipt,
    DateTime? at,
  }) : at = at ?? DateTime.now().toUtc();

  /// Transport-independent agent name (MCP clientInfo name, harness
  /// actor id, or a plain string for code callers).
  final String agentId;

  /// Surface key the agent acts on (windowId, endpoint URI, or the
  /// focused-tier sentinel).
  String surface;

  /// Last pointer position in surface coordinates; null when the agent
  /// has not pointed yet.
  double? pointerX;
  double? pointerY;

  /// The last act verb (click/navigate/setValue/…).
  String? lastVerb;

  /// One-line receipt of the last act.
  String? lastReceipt;

  /// When this record was last updated (UTC).
  DateTime at;

  /// Serializes for the presence poll.
  Map<String, Object?> toJson() => {
    'agentId': agentId,
    'surface': surface,
    if (pointerX != null) 'pointerX': pointerX,
    if (pointerY != null) 'pointerY': pointerY,
    if (lastVerb != null) 'lastVerb': lastVerb,
    if (lastReceipt != null) 'lastReceipt': lastReceipt,
    'at': at.toIso8601String(),
  };
}

/// In-process presence registry. The MCP server owns one instance; the
/// host's lens pane polls it (through `automation_presence` or a direct
/// in-process call) to draw agent pointers.
final class PresenceBus {
  final Map<String, PresenceRecord> _records = {};

  /// Records (or updates) an agent's presence on [surface].
  ///
  /// [receipt] overwrites the last receipt; [pointer] is normalized
  /// (0..1) when known.
  void record(
    String agentId,
    String surface, {
    (double, double)? pointer,
    String? verb,
    String? receipt,
  }) {
    final existing = _records[agentId];
    if (existing == null) {
      _records[agentId] = PresenceRecord(
        agentId: agentId,
        surface: surface,
        pointerX: pointer?.$1,
        pointerY: pointer?.$2,
        lastVerb: verb,
        lastReceipt: receipt,
      );
      return;
    }
    existing
      ..surface = surface
      ..at = DateTime.now().toUtc();
    if (pointer != null) {
      existing
        ..pointerX = pointer.$1
        ..pointerY = pointer.$2;
    }
    if (verb != null) existing.lastVerb = verb;
    if (receipt != null) existing.lastReceipt = receipt;
  }

  /// Drops an agent's presence (session detach, explicit leave).
  void remove(String agentId) => _records.remove(agentId);

  /// Presence for one agent, or null.
  PresenceRecord? of(String agentId) => _records[agentId];

  /// All live presence records, oldest update first.
  List<PresenceRecord> all() {
    final records = _records.values.toList()
      ..sort((a, b) => a.at.compareTo(b.at));
    return records;
  }

  /// Agents other than [agentId] currently on [surface] — the soft
  /// collision set for receipt warnings.
  List<PresenceRecord> othersOn(String agentId, String surface) => [
    for (final record in _records.values)
      if (record.agentId != agentId && record.surface == surface) record,
  ];

  /// Drops everything (server shutdown).
  void clear() => _records.clear();
}
