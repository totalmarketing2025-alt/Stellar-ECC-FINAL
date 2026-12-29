/// Best-effort process counters. No message IDs, peers, or content leave the client.
class UsageCounts {
  static int sent = 0;
  static int delivered = 0;
  static int completed = 0;
  static int failed = 0;

  static List<int> snapshot() => [sent, delivered, completed, failed];

  static void reset() {
    sent = delivered = completed = failed = 0;
  }
}
