// Session feedback for the smart «Моя волна»: one event per
// complete / skip / like / dislike. Sent to the account server with the next
// wave request (POST /api/music/wave) and cleared after the answer.
class WaveFeedback {
  WaveFeedback._();

  static const int _cap = 50;
  static final List<Map<String, dynamic>> _events = [];
  static final Set<Map<String, dynamic>> _inFlight = Set<Map<String, dynamic>>.identity();

  /// `outcome`: complete | partial | skip | like | dislike.
  static void note(
    String source,
    String id,
    String title,
    String artist,
    String outcome, {
    bool inWave = true,
    double? listenedSec,
  }) {
    _events.add({
      'source': source,
      'id': id,
      'title': title,
      'artist': artist,
      'outcome': outcome,
      'in_wave': inWave,
      if (listenedSec != null && listenedSec > 0) 'listened_sec': listenedSec,
    });
    if (_events.length > _cap) {
      final dropped = _events.sublist(0, _events.length - _cap);
      _inFlight.removeAll(dropped);
      _events.removeRange(0, _events.length - _cap);
    }
  }

  /// The events so far (the `feedback` field of the wave request).
  static List<Map<String, dynamic>> peek() => List.unmodifiable(_events);

  /// Claims pending events that are not already in-flight so concurrent
  /// `/api/music/wave` and `/api/music/wave/feedback` calls never double-send
  /// the same skip/dislike event.
  static List<Map<String, dynamic>> claim() {
    final batch = <Map<String, dynamic>>[
      for (final e in _events)
        if (!_inFlight.contains(e)) e,
    ];
    _inFlight.addAll(batch);
    return batch;
  }

  /// Releases claimed events back to pending when a request fails before completion.
  static void release(Iterable<Map<String, dynamic>> sent) {
    _inFlight.removeAll(sent);
  }

  /// Removes only the exact event objects that were sent in a completed wave request,
  /// preserving any events recorded while the request was in flight.
  static void consume(Iterable<Map<String, dynamic>> sent) {
    final ids = Set<Map<String, dynamic>>.identity()..addAll(sent);
    _events.removeWhere(ids.contains);
    _inFlight.removeAll(ids);
  }

  /// Clears all pending events.
  static void clear() {
    _events.clear();
    _inFlight.clear();
  }
}
