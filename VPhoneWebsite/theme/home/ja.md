---
pageType: home

hero:
  name: vphone
  text: "Apple Silicon Mac で動く仮想 iPhone"
  tagline: "セキュリティ研究、リバースエンジニアリング、デバッグのために。"

screenshot: "Mac 上の仮想 iPhone と、ゲストの root シェルを開いたターミナル"

# Facts from each project's website and repository, 2026-12-24.
related:
  title: "関連プロジェクト"
  items:
    - { name: iDroid, details: "Android で iOS を実行", link: "https://idroid.run/" }
    - { name: Carryseed, details: "Mac で iOS を実行、iDroid のフォーク", link: "https://carryseed.com/" }
    - { name: Corellium, details: "商用、クラウドまたはオンサイト", link: "https://www.corellium.com/" }
  marks: { yes: "対応", no: "非対応", partly: "実験的" }
  columns: [vphone, Carryseed, iDroid, Corellium]
  rows:
    - ["環境", "Mac", "Mac", "Android", "クラウド"]
    - ["Apple のカーネル", "yes", "no", "no", "yes"]
    - ["オープンソース", "yes", "yes", "yes", "no"]
    - ["iOS", "yes", "yes", "yes", "yes"]
    - ["watchOS", "yes", "yes", "partly", "no"]
    - ["tvOS", "yes", "yes", "partly", "no"]
    - ["visionOS", "yes", "yes", "no", "no"]
---
