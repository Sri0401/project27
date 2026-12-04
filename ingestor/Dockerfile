# Build stage: compile, test and package a single runnable jar.
FROM maven:3.10.2-eclipse-temurin-21 AS build
WORKDIR /src
COPY pom.xml .
RUN mvn -B -q dependency:go-offline
COPY src ./src
RUN mvn -B -q package

# Runtime stage: small JRE image running as a non-root user.
FROM eclipse-temurin:21-jre-alpine
# Apply Alpine security fixes released since the base image was built.
RUN apk upgrade --no-cache
RUN addgroup -S app && adduser -S app -G app
USER app
COPY --from=build /src/target/ingestor.jar /app/ingestor.jar
ENTRYPOINT ["java", "-jar", "/app/ingestor.jar"]
