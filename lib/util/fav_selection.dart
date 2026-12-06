// 收藏夹批量选中与批量隐藏/取消隐藏的纯逻辑辅助函数。
//
// 与 UI/持久化解耦，便于单元测试覆盖跨分区选择、全选/反选、
// 刷新后裁剪失效项以及隐藏撤销等边界情况。

/// 切换单个收藏夹的选中状态，返回新集合（不修改入参）。
Set<int> toggleFavSelection(Set<int> selected, int id) {
  final next = Set<int>.of(selected);
  if (!next.remove(id)) {
    next.add(id);
  }
  return next;
}

/// 候选列表非空且全部在 [selected] 中时返回 true。
bool isAllFavsSelected(Set<int> selected, Iterable<int> candidateIds) {
  var hasAny = false;
  for (final id in candidateIds) {
    hasAny = true;
    if (!selected.contains(id)) return false;
  }
  return hasAny;
}

/// 对指定分区（[candidateIds]）执行「全选 / 取消全选」，保留其他分区的已选项。
Set<int> toggleSelectAllFavs(Set<int> selected, Iterable<int> candidateIds) {
  final ids = candidateIds.toSet();
  if (ids.isEmpty) return Set<int>.of(selected);
  final next = Set<int>.of(selected);
  if (isAllFavsSelected(selected, ids)) {
    next.removeAll(ids);
  } else {
    next.addAll(ids);
  }
  return next;
}

/// 列表刷新后移除已不在可见集合中的旧选中项。
Set<int> pruneFavSelection(Set<int> selected, Iterable<int> validIds) {
  final valid = validIds.toSet();
  return selected.where(valid.contains).toSet();
}

/// 合并批量隐藏项，返回更新后的隐藏集合与本次新增隐藏的 id（供撤销/回滚使用）。
({Set<int> nextHidden, Set<int> newlyHidden}) applyBatchHide(
  Set<int> currentHidden,
  Iterable<int> toHide,
) {
  final newlyHidden = toHide.toSet().difference(currentHidden);
  final nextHidden = {...currentHidden, ...newlyHidden};
  return (nextHidden: nextHidden, newlyHidden: newlyHidden);
}

/// 撤销一次批量隐藏：仅移除本次新增的 id，不影响此前已隐藏的收藏夹。
Set<int> revertBatchHide(Set<int> currentHidden, Iterable<int> newlyHidden) {
  return currentHidden.difference(newlyHidden.toSet());
}

/// 批量取消隐藏，返回更新后的隐藏集合与本次实际取消的 id。
({Set<int> nextHidden, Set<int> removed}) applyBatchUnhide(
  Set<int> currentHidden,
  Iterable<int> toUnhide,
) {
  final removed = toUnhide.toSet().intersection(currentHidden);
  final nextHidden = currentHidden.difference(removed);
  return (nextHidden: nextHidden, removed: removed);
}
