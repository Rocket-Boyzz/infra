# syntax=docker/dockerfile:1
# backend(Spring Boot) 이미지. 빌드 컨텍스트는 backend 저장소 루트다.
#   docker build -f infra/docker/backend.Dockerfile backend/
# 테스트는 backend CI가 돌리므로 여기서는 실행 jar만 만든다.

FROM eclipse-temurin:21-jdk AS build
WORKDIR /src

# 의존성 다운로드를 소스와 분리해 캐시를 살린다.
COPY gradlew settings.gradle build.gradle ./
COPY gradle gradle
RUN sed -i 's/\r$//' gradlew && chmod +x gradlew \
 && ./gradlew --no-daemon --quiet dependencies > /dev/null

COPY src src
RUN ./gradlew --no-daemon --quiet bootJar -x test \
 && cp build/libs/*.jar /app.jar

FROM eclipse-temurin:21-jre
RUN useradd --system --uid 10001 --no-create-home app
WORKDIR /app
COPY --from=build /app.jar app.jar
USER app
EXPOSE 8080
# 힙 상한은 컨테이너 메모리 상한(compose의 mem_limit 960m, deploy/dev/backend.compose.yaml)의 60%다. 약 576MiB로, 7일 실측 최대 464MiB(ROC-144)보다 크다.
# 나머지 40%는 힙 밖 몫이다(Metaspace·코드 캐시 등 비힙 최대 약 186MiB, 스레드 스택, JIT·GC 작업 메모리).
# 컨테이너 안에서 MaxRAMPercentage는 서버 전체가 아니라 컨테이너 상한을 기준으로 계산된다. 이전의 75%는 상한이 없어 서버 전체(1,909MiB)의 75%, 약 1,434MiB였다.
# ExitOnOutOfMemoryError는 힙이 모자라면 JVM을 멈춰 두지 않고 프로세스를 끝낸다. 그러면 compose의 restart: unless-stopped가 컨테이너를 다시 띄운다.
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=60", "-XX:+ExitOnOutOfMemoryError", "-jar", "app.jar"]
