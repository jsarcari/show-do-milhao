# Imagem com JDK 17 + Maven (tudo o que o projeto precisa para compilar e rodar).
# Spring Boot + Tomcat embutido + JSP (tomcat-jasper) + JUnit ficam no cache do Maven.
FROM maven:3.9-eclipse-temurin-17

WORKDIR /app

# 1) Baixa as dependências antes de copiar o código (cache de camada do Docker)
COPY pom.xml .
RUN mvn -B dependency:go-offline

# 2) Copia o código-fonte e compila (testes dependem do MongoDB, então ficam de fora do build)
COPY src ./src
RUN mvn -B -DskipTests compile

# Tomcat embutido do Spring Boot
EXPOSE 8080

# 3) Executa o jogo ao iniciar o container (equivale a rodar a main de ShowdomilhaoApplication)
ENTRYPOINT ["mvn", "-B", "spring-boot:run"]