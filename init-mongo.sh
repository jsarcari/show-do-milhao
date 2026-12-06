#!/bin/bash
# Inicializa o cluster MongoDB fragmentado do Show do Milhão.
# É idempotente: pode rodar várias vezes sem duplicar nada.
set -euo pipefail

export DB_NAME="Show_do_Milhao"
export ADMIN_USER="admin"
export ADMIN_PWD="admin123"
ROUTER_HOST="mongo-router"
ROUTER_PORT=27021
URI="mongodb://${ADMIN_USER}:${ADMIN_PWD}@${ROUTER_HOST}:${ROUTER_PORT}/${DB_NAME}?authSource=admin"

# Aguarda o host responder a um ping
wait_for() { # host port
  until mongosh --quiet --host "$1" --port "$2" --eval "db.adminCommand({ping:1}).ok" >/dev/null 2>&1; do
    echo "Aguardando $1:$2 ..."; sleep 2
  done
}

# Inicia o replica set apenas se ainda não foi iniciado
init_replset() { # host port config
  mongosh --quiet --host "$1" --port "$2" --eval "
    try { rs.status(); print('Replica set ja inicializado em $1'); }
    catch (e) { printjson(rs.initiate($3)); }"
}

# Aguarda o replica set eleger um primário
wait_primary() { # host port
  until [ "$(mongosh --quiet --host "$1" --port "$2" --eval 'print(db.hello().primary ? "yes" : "no")')" = "yes" ]; do
    echo "Aguardando primario em $1:$2 ..."; sleep 2
  done
}

# Executa JS no mongosh com novas tentativas
mongo_eval() { # host port js
  local n=0
  until mongosh --quiet --host "$1" --port "$2" --eval "$3"; do
    n=$((n+1))
    if [ "$n" -ge 30 ]; then echo "Falha apos 30 tentativas" >&2; return 1; fi
    echo "Tentativa $n falhou, repetindo em 3s..."; sleep 3
  done
}

echo "==> Servidores de configuracao"
for h in mongo-config1 mongo-config2 mongo-config3; do wait_for "$h" 27018; done
init_replset mongo-config1 27018 '{_id:"serverConfig",configsvr:true,members:[{_id:0,host:"mongo-config1:27018"},{_id:1,host:"mongo-config2:27018"},{_id:2,host:"mongo-config3:27018"}]}'
wait_primary mongo-config1 27018

echo "==> Fragmento 1"
for h in mongo-shard1a mongo-shard1b mongo-shard1c; do wait_for "$h" 27019; done
init_replset mongo-shard1a 27019 '{_id:"shard1",members:[{_id:0,host:"mongo-shard1a:27019"},{_id:1,host:"mongo-shard1b:27019"},{_id:2,host:"mongo-shard1c:27019"}]}'
wait_primary mongo-shard1a 27019

echo "==> Fragmento 2"
for h in mongo-shard2a mongo-shard2b mongo-shard2c; do wait_for "$h" 27020; done
init_replset mongo-shard2a 27020 '{_id:"shard2",members:[{_id:0,host:"mongo-shard2a:27020"},{_id:1,host:"mongo-shard2b:27020"},{_id:2,host:"mongo-shard2c:27020"}]}'
wait_primary mongo-shard2a 27020

echo "==> Roteador (mongos)"
wait_for "$ROUTER_HOST" "$ROUTER_PORT"
mongo_eval "$ROUTER_HOST" "$ROUTER_PORT" '
  sh.addShard("shard1/mongo-shard1a:27019,mongo-shard1b:27019,mongo-shard1c:27019");
  sh.addShard("shard2/mongo-shard2a:27020,mongo-shard2b:27020,mongo-shard2c:27020");
'

echo "==> Usuario administrador"
mongo_eval "$ROUTER_HOST" "$ROUTER_PORT" '
  const adminDb = db.getSiblingDB("admin");
  if (!adminDb.getUser(process.env.ADMIN_USER)) {
    adminDb.createUser({
      user: process.env.ADMIN_USER,
      pwd: process.env.ADMIN_PWD,
      roles: [
        { role: "userAdminAnyDatabase", db: "admin" },
        { role: "readWriteAnyDatabase", db: "admin" }
      ]
    });
    print("Usuario criado");
  } else { print("Usuario ja existe"); }
'

echo "==> Banco, colecoes e fragmentacao"
mongo_eval "$ROUTER_HOST" "$ROUTER_PORT" '
  const d = db.getSiblingDB(process.env.DB_NAME);
  const existentes = d.getCollectionNames();

  if (!existentes.includes("questions")) {
    d.createCollection("questions", {
      validator: { $jsonSchema: {
        bsonType: "object",
        additionalProperties: false,
        required: ["_id", "id", "question", "correct_answer", "difficulty", "category", "incorrect_answers"],
        properties: {
          _id: { bsonType: "objectId", description: "Mongo object Id" },
          id: { bsonType: "int", description: "must be an integer and is required" },
          question: { bsonType: "string", description: "must be a string and is required" },
          correct_answer: { bsonType: "string", description: "must be a string and is required" },
          difficulty: { enum: ["easy", "medium", "hard"], description: "can only be one of the enum values and is required" },
          category: { enum: ["Conhecimentos gerais", "Português e literatura", "Ciências", "História e política", "Matemática", "Filmes, desenhos e televisão", "Geografia", "Esportes"], description: "can only be one of the enum values and is required" },
          gpa: { bsonType: ["double"], description: "must be a double if the field exists" },
          incorrect_answers: { bsonType: "array", minItems: 3, maxItems: 3, items: { bsonType: "string" }, description: "array of 3 elements of string type" }
        }
      } }
    });
  }

  if (!existentes.includes("scores")) {
    d.createCollection("scores", {
      validator: { $jsonSchema: {
        bsonType: "object",
        required: ["name", "premium"],
        properties: {
          name: { bsonType: "string", description: "must be a string and is required" },
          premium: { bsonType: "double", description: "must be a double and is required" }
        }
      } }
    });
  }

  sh.enableSharding(process.env.DB_NAME);
  sh.shardCollection(process.env.DB_NAME + ".questions", { _id: 1 });
  sh.shardCollection(process.env.DB_NAME + ".scores", { _id: 1 });
'

echo "==> Importando questoes"
TOTAL=$(mongosh --quiet "$URI" --eval 'print(db.questions.countDocuments({}))')
if [ "$TOTAL" = "0" ]; then
  mongoimport --uri "$URI" --collection questions --file /questions.json --jsonArray
else
  echo "Colecao questions ja possui $TOTAL documentos, importacao ignorada."
fi

echo "==> Cluster pronto!"