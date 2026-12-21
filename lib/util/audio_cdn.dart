/// PCDN（用户侧节点，如 xy*.mcdn.bilivideo.cn:8082、*.szbdyd.com）常
/// 连不上或建连后直接断开（#22 日志：Connection closed before full
/// header was received），排到 upos 等正规 CDN 之后；同类保持原顺序
List<Uri> orderCdnCandidates(Iterable<String> urls) {
  final uris = <Uri>[];
  for (final u in urls) {
    final uri = Uri.tryParse(u);
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        !uris.contains(uri)) {
      uris.add(uri);
    }
  }
  bool isPcdn(Uri u) =>
      u.host.contains('.mcdn.bilivideo.') || u.host.endsWith('.szbdyd.com');
  return [...uris.where((u) => !isPcdn(u)), ...uris.where(isPcdn)];
}
