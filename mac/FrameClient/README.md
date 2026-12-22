# 经典片库兼容检查

`bundle.py` 为 WebKit 回归测试准备基于旧快照的片库视图，供 `TaxonomyLibraryTests` 检查收藏、标题、来源、浏览位置和交互行为。生成的资源只用于测试。

正式应用通过 [Frame 片库](../FrameV2/README.md) 的主线构建打包。经典视图直接读取同一份 V2 数据。
