<p align="center">
  <img src="AppIcon.png" width="160" alt="NotchIsland 아이콘">
</p>

<h1 align="center">NotchIsland</h1>

<p align="center">
  MacBook의 노치를 <b>다이나믹 아일랜드</b>처럼.<br>
  웃는 얼굴이 날씨를 알려주고, 음악에 춤추고, 말을 걸면 대답합니다.
</p>

---

## ✨ 기능

| 기능 | 설명 |
|---|---|
| 🙂 표정 | 평소에는 노치 오른쪽의 웃는 얼굴, 왼쪽에는 날씨 |
| 🌡️ 온도 | 2D 기판과 CPU에 온도만큼 액체가 차오름 |
| 🔋 배터리 | 리퀴드 글래스 배터리, 충전 시 회전 애니메이션 |
| 💾 메모리 | 하드 디스크 모양에 사용량만큼 액체 표시 |
| 🎵 음악 반응 | 소리 크기에 따라 움직이는 막대 6개 |
| 🎙️ 음성 AI | "헤이 로보"로 호출, "고마워"로 종료 |
| ⛅ 날씨 질문 | 현재 날씨와 오늘·내일 예보를 AI가 답변 |
| 📶 Wi-Fi | 네트워크 변경, 연결 속도를 액체로 표시 |
## 📋 필요한 것

- 노치가 있는 MacBook (Apple Silicon)
- macOS 13 이상
- Xcode Command Line Tools: `xcode-select --install`
- AI 기능을 쓰려면 Gemini API 키

## 🚀 설치

```bash
git clone https://github.com/comosceo50-ui/notch-island.git
cd notch-island
bash install.sh
```

ZIP으로 받았다면 압축을 푼 폴더에서 `bash install.sh`를 실행하세요.
앱은 `~/Applications/NotchIsland.app`에 설치됩니다.

## 🎮 사용법

- **정보 보기:** 노치에 마우스를 올리고 탭을 선택합니다.
- **AI 부르기:** "헤이 로보" → 질문 → "고마워"
- **설정:** 메뉴 막대의 ☺︎에서 API 키, 날씨 지역, 음악 반응, 호출어, 리퀴드 글래스를 바꿉니다.

## 🔐 권한과 개인정보

| 권한 | 용도 |
|---|---|
| 마이크, 음성 인식 | 호출어와 음성 질문 |
| 화면 및 시스템 오디오 녹음 | 음악의 소리 크기 계산 (저장·전송하지 않음) |

- 호출어를 켜면 마이크가 계속 켜져 있습니다. 기기 내 인식이 지원되지 않으면 소리가 Apple 서버로 전송될 수 있습니다.
- AI에게 한 **질문 음성과 글은 Google로 전송**됩니다.
- API 키는 macOS 키체인에 저장됩니다. 코드나 저장소에 넣지 마세요.
- [Gemini API 약관](https://ai.google.dev/gemini-api/terms)상 API는 만 18세 이상만 사용할 수 있습니다.

## 🛠️ 문제 해결

- **앱이 안 보여요:** Dock에 아이콘이 없는 앱입니다. 노치 화면과 메뉴 막대의 ☺︎를 확인하세요.
- **음악에 반응하지 않아요:** 권한을 켠 뒤 앱을 다시 실행하세요.
- **키체인 암호를 물어요:** 맥 로그인 암호를 입력하고 "항상 허용"을 누르세요.
- **온도가 `—`로 나와요:** 해당 맥에서 센서를 읽지 못한 것입니다.

## ⚠️ 알아두기

- 온도는 Apple의 비공개 API로 읽은 **추정치**입니다.
- 영상 등 다른 소리에도 음악 아이콘이 반응합니다.
- 개인 프로젝트이며 Apple과 관련이 없습니다.

## 🙏 사용한 서비스

- 날씨: [Open-Meteo](https://open-meteo.com)
- AI: Google Gemini API
