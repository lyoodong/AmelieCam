# AmelieCam 작업 지침

영화 색을 입히는 아이폰 카메라 앱(브랜드 **BDNM**). 구조와 파일 설명은 `README.md`에 있다.

**세션을 시작하면 작업 전에 [`BACKGROUND_HISTORY.md`](BACKGROUND_HISTORY.md)를 먼저 끝까지 읽는다.** 지금까지의 결정과 이유, 이미 거절된 안이 적혀 있다.

## 사용자 지시 (항상 지킬 것)

### 작업 방식
- 코드를 수정하면 커밋까지만 한다. 원격 푸시는 사용자가 하라고 할 때만 한다. 순서는 아래 "커밋과 푸시"를 따른다.
- 답변은 한국어 존댓말로 짧게. 완료 보고는 AS-IS → TO-BE.
- 시안은 하나만 만든다. 토큰을 낭비하지 않는다.
- "적용해"라고 하면 확인을 되묻지 말고 바로 적용한다. "의견", "제안", "검토만"이라고 하면 수정하지 않고 의견만 낸다.
- 화면을 채우려고 쓸데없는 기능을 넣지 않는다.
- 사용자가 좋다고 한 버튼 모양이나 배치는 요청받은 부분만 바꾸고 나머지는 그대로 둔다.

### 필터(LUT)
- 룩을 크게 바꿀 때는 기존 `.cube`를 지우지 않고 다음 번호로 새로 만든다(`Amelie7` 등). 작은 조정은 최신 버전을 바로 고친다.
- 새 버전을 만들면 앱의 버전 토글에도 넣는다("새 필터 버전 추가" 참고).
- 낮, 밤, 실내, 실외에서 두루 쓸 수 있어야 한다. 과보정 없는 필름 톤이 목표다.
- 시험 사진은 연출된 사진이 아니라 사람들이 일상에서 아이폰으로 찍은 사진을 쓴다. 남의 사진이므로 저장소에는 넣지 않는다(CC0 사진은 예외).
- 콜 미 바이 유어 네임은 아직 앱으로 만들지 않는다.
- 엔진 효과(`film_engine.c`의 `VERSIONS`)는 사용자가 버전을 남기라고 할 때만 새 줄을 추가하고, 아니면 마지막 줄을 고친다.

### 앱
- 앱 이름의 "어퍼스트로피"는 **&**를 뜻한다: BDNM T&O, BDNM G&R, BDNM P&Y.
- 영화 제목은 앱 이름, 부제, 키워드, 스크린샷에 쓰지 않는다.
- 앱은 세로 고정이고 촬영 화면의 UX만 가로다. 사진은 어느 방향으로 찍든 가로로 저장한다.
- 셀카는 없다. 화면비는 1.43:1과 2.39:1 두 가지다.
- 같은 픽셀을 넣으면 앱과 PC 검사 도구의 결과가 바이트까지 같아야 한다. 엔진에서 libm과 FMA를 쓰지 않는다.
- 화면을 바꾸면 `Wireframe.html`과 `MockupFrame.html`도 함께 고친다.

### 말뜻
사용자는 음성 입력을 자주 써서 오탈자가 많다. 럿 = LUT, 안부 = 암부, 중경상림·중장상림·중경 항민 = 중경삼림, 아멜리아 = 아멜리에, 데뷔 = 대비, 플래딜러스트 = 플랫 일러스트.

## 새 필터 버전 추가

1. `Tools/make_lut.py`에 룩 함수를 추가하고 `FUNCTIONS`에 등록한 뒤 `python3 Tools/make_lut.py`
2. `git status`로 기존 `.cube`가 바뀌지 않았는지 확인
3. `AmelieCam/Film.swift`의 해당 `luts` 끝에 이름 추가
4. `project.pbxproj`에 네 곳 추가: PBXBuildFile, PBXFileReference, LUT 그룹, 해당 타깃의 Resources. 빠지면 앱이 켜지자마자 종료된다.
5. `README.md` 표의 버전 범위 수정

## 테스트 절차

준비(처음 한 번): `cd Tools/check && npm install --no-package-lock`, gcc. WSL에서 실행한다. 시험 사진은 `node Tools/check/photos.js`로 `~/ameliecam-photos`에 받는다.

| 바꾼 것 | 실행할 것 |
|---|---|
| Swift, Xcode 프로젝트 | 1 |
| LUT | 1, 2, 3 |
| `film_engine.c`, `lens_blur.c` | 2, 3 |
| 화면 배치 | 1, 4 |

1. **문법과 프로젝트 연결**: `node --liftoff-only Tools/check/check.js`
   - Swift 문법, 끊긴 참조, 앱별 LUT·아이콘·이름·스키마를 확인한다. 타입 오류는 잡지 못한다.
2. **LUT와 엔진**: `python3 Tools/check/engine.py`
   - 최대 계단 0.14 이하(크면 색 경계가 얼룩짐), 회색 역전 0, 메모리 오류 없음
3. **눈으로 비교**: `node Tools/check/compare.js 출력.png LUT/이전.cube,LUT/새.cube $HOME/ameliecam-photos/friends2.jpg,$HOME/ameliecam-photos/street.jpg`
   - 얼굴, 밤, 실내, 풍경을 고루 본다. 피부색이 물들지 않는지, 어두운 곳이 얼룩지지 않는지 확인한다.
4. **화면 배치**: `Wireframe.html`을 고쳐 크롬 헤드리스로 캡처해 확인한다. 모형을 보낼 때는 실제 화면이 아니라고 밝힌다.
5. `git diff --check`

WSL에서는 Xcode 빌드와 실제 아이폰 동작을 확인할 수 없다. 보고할 때 확인하지 못했다고 밝힌다. 사용자가 맥에서 pull 받아 `BDNM-TNO`, `BDNM-GNR`, `BDNM-PNY` 스키마로 빌드해 본다.

## 커밋과 푸시

- 앱에 들어가는 파일을 바꿔 푸시하면 GitHub가 바로 빌드해 TestFlight에 올린다. 공개 저장소인 동안은 무료이고, 출시 후 비공개로 돌리면 맥 빌드 시간이 사용량에서 빠진다. 공개인 동안은 `https://api.github.com/repos/lyoodong/AmelieCam/actions/runs`로 결과를 확인해 보고한다.
- 커밋 형식은 전역 지침을 따른다: `[feat] 제목` + Description / AS-IS / TO-BE. Co-Authored-By 같은 서명 줄은 넣지 않는다.
- WSL git에는 작성자와 로그인 정보가 없다. 작성자는 지난 커밋의 값을 `-c user.name`, `-c user.email`로 넘기고, fetch와 push는 윈도우 git(`/mnt/c/Program Files/Git/cmd/git.exe`)을 쓴다.
- 푸시 순서 (사용자가 푸시하라고 했을 때만)
  1. `fetch origin`
  2. `git log HEAD..origin/main`이 비어 있는지 확인
  3. 비어 있으면 `push --force-with-lease origin main`
  4. 원격에만 있는 커밋이 있으면 덮어쓰지 않는다. 사용자가 맥에서 올린 것일 수 있으므로 내용을 보고 그 위에 rebase하고 사용자에게 알린다.
- 이 푸시 규칙은 이 저장소에만 해당한다.
