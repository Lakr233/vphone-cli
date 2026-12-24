---
pageType: home

hero:
  name: vphone
  text: "Apple Silicon Mac에서 실행하는 가상 iPhone"
  tagline: "보안 연구, 리버스 엔지니어링, 디버깅용."

screenshot: "Mac의 가상 iPhone과 게스트의 root 셸을 연 터미널"

# Facts from each project's website and repository, 2026-12-24.
related:
  title: "관련 프로젝트"
  items:
    - { name: iDroid, details: "Android에서 iOS 실행", link: "https://idroid.run/" }
    - { name: Carryseed, details: "Mac에서 iOS 실행, iDroid의 포크", link: "https://carryseed.com/" }
    - { name: Corellium, details: "상용, 클라우드 또는 현장 설치", link: "https://www.corellium.com/" }
  marks: { yes: "지원", no: "미지원", partly: "실험적" }
  columns: [vphone, Carryseed, iDroid, Corellium]
  rows:
    - ["플랫폼", "Mac", "Mac", "Android", "클라우드"]
    - ["Apple 커널", "yes", "no", "no", "yes"]
    - ["오픈 소스", "yes", "yes", "yes", "no"]
    - ["iOS", "yes", "yes", "yes", "yes"]
    - ["watchOS", "yes", "yes", "partly", "no"]
    - ["tvOS", "yes", "yes", "partly", "no"]
    - ["visionOS", "yes", "yes", "no", "no"]
---
