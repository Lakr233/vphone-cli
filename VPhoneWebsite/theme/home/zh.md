---
pageType: home

hero:
  name: vphone
  text: "在 Apple Silicon Mac 上运行虚拟 iPhone"
  tagline: "用于安全研究、逆向工程和调试。"

screenshot: "Mac 上的虚拟 iPhone，旁边的终端里是客户机的 root shell"

# Facts from each project's website and repository, 2026-12-24.
related:
  title: "相关项目"
  items:
    - { name: iDroid, details: "在 Android 上运行 iOS", link: "https://idroid.run/zh/" }
    - { name: Carryseed, details: "在 Mac 上运行 iOS，iDroid 的分支", link: "https://carryseed.com/" }
    - { name: Corellium, details: "商业服务，云端或本地部署", link: "https://www.corellium.com/" }
  marks: { yes: "是", no: "否", partly: "实验性" }
  columns: [vphone, Carryseed, iDroid, Corellium]
  rows:
    - ["平台", "Mac", "Mac", "Android", "云端"]
    - ["Apple 内核", "yes", "no", "no", "yes"]
    - ["开源", "yes", "yes", "yes", "no"]
    - ["iOS", "yes", "yes", "yes", "yes"]
    - ["watchOS", "yes", "yes", "partly", "no"]
    - ["tvOS", "yes", "yes", "partly", "no"]
    - ["visionOS", "yes", "yes", "no", "no"]
---
