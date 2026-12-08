# MapX 2.0 重建工程

## 开发边界
- 唯一仓库：huangenxu-prog/MapX。
- 重建分支：rebuild/navigation-core；保留 main 及历史成果，不覆盖。
- 第一阶段只做源码审计、开源组件评估、导航能力验证；不预设最终引擎，不重做 UI，不构建正式 IPA。
- 不依赖 NEO 闭源 APK，不复制私有代码，不绕过 SDK 授权。

## 目标
面向中国大陆道路的原生 iOS 极简驾车导航客户端。优先复用成熟技术，无广告、无账号、无冗余生活服务。

## 候选技术（待实际验证）
- CoMaps: https://github.com/comaps/comaps — 完整导航客户端、车道引导、CarPlay 参考。
- Ferrostar: https://github.com/stadiamaps/ferrostar — 开源导航引擎候选。
- 高德 iOS HelloCarPlay: https://github.com/amap-demo/iOS-HelloCarPlay — 国内导航 SDK 集成参考；SDK 本身非开源，须核对授权。
- Organic Maps: https://github.com/organicmaps/organicmaps — 离线导航参考。

## 验证门槛
1. 审计原 MapX 源码与历史失败原因。
2. 核对候选源码、许可证、依赖、iOS 构建要求、维护状态及中国大陆地图数据适用性。
3. 验证地图显示、定位、路线规划、语音、偏航重算、实时路况。
4. 独立验证车道方向引导、真正的全屏 3D 车道级导航、红绿灯倒计时，明确公开 API、授权及费用；不将车道图标等同于车道级定位。
5. 验证 CarPlay API 和 Apple entitlement；区分模拟器与真机能力。
6. 基于证据选择技术基座，再开发最小导航原型，最后设计界面。

## 验收原则
记录每项功能的可用性、证据、限制、费用与真机测试结果。不虚报功能，不以设计图代替运行结果，不将未经验证的能力标记为完成。
