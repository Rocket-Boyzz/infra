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
ENTRYPOINT ["java", "-XX:MaxRAMPercentage=75", "-jar", "app.jar"]
