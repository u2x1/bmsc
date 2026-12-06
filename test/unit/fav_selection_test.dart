import 'package:bmsc/util/fav_selection.dart';
import 'package:test/test.dart';

void main() {
  group('fav_selection', () {
    test('toggleFavSelection 切换选中且不修改原集合', () {
      final initial = <int>{1, 2};
      final added = toggleFavSelection(initial, 3);
      expect(added, {1, 2, 3});
      expect(initial, {1, 2});

      final removed = toggleFavSelection(added, 2);
      expect(removed, {1, 3});
    });

    test('isAllFavsSelected 空候选为 false，全包含时为 true', () {
      expect(isAllFavsSelected({1, 2}, const []), isFalse);
      expect(isAllFavsSelected({1, 2}, [1, 2]), isTrue);
      expect(isAllFavsSelected({1, 2, 9}, [1, 2]), isTrue);
      expect(isAllFavsSelected({1}, [1, 2]), isFalse);
    });

    test('toggleSelectAllFavs 分区全选与取消全选不影响另一分区已选项', () {
      // 假设 1/2 为我的收藏夹，10/11 为收藏的收藏夹
      final selected = <int>{1};
      final afterSelectCollected = toggleSelectAllFavs(selected, [10, 11]);
      expect(afterSelectCollected, {1, 10, 11});

      final afterUnselectCollected =
          toggleSelectAllFavs(afterSelectCollected, [10, 11]);
      expect(afterUnselectCollected, {1});

      // 空分区不改动已选项
      expect(toggleSelectAllFavs({1}, const []), {1});
    });

    test('pruneFavSelection 剔除刷新后已消失的 id', () {
      expect(pruneFavSelection({1, 2, 3}, [2, 3, 4]), {2, 3});
      expect(pruneFavSelection({1, 2}, const []), isEmpty);
    });

    test('applyBatchHide 与 revertBatchHide 保留原有隐藏项', () {
      final current = <int>{100};
      final res = applyBatchHide(current, [100, 1, 2]);
      expect(res.newlyHidden, {1, 2});
      expect(res.nextHidden, {100, 1, 2});

      // 撤销只移除本次新增的 1 和 2，不误删原有的 100
      final reverted = revertBatchHide(res.nextHidden, res.newlyHidden);
      expect(reverted, {100});
    });

    test('applyBatchUnhide 仅移除确实在隐藏集中的项', () {
      final current = <int>{10, 20, 30};
      final res = applyBatchUnhide(current, [20, 99]);
      expect(res.removed, {20});
      expect(res.nextHidden, {10, 30});
    });
  });
}
