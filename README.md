# Servidor web em sub-rede privada com ALB e SSM

Servidor web em sub-rede privada atrás de um Application Load Balancer, com acesso por SSM (sem SSH), provisionado com Terraform.

## Resumo em 30 segundos

Neste projeto construí, por código, uma arquitetura de nuvem mais próxima da usada em produção: o **servidor fica numa área privada, sem endereço público**, e os visitantes chegam por um **balanceador de carga**. A administração é feita por um acesso seguro da AWS, **sem abrir nenhuma porta** e sem chaves para guardar. Tudo é criado e removido com poucos comandos.

## Arquitetura

```mermaid
flowchart TB
    NET(("Internet")) -->|"HTTP 80"| ALB

    subgraph VPC["VPC 10.0.0.0/16"]
        direction TB
        subgraph PUB["Sub-redes públicas (2 zonas)"]
            ALB["Application Load Balancer"]
            NAT["NAT Gateway"]
        end
        subgraph PRIV["Sub-rede privada"]
            EC2["EC2 t3.micro<br/>sem IP público"]
        end
    end

    ALB -->|"porta 80, somente do security group do ALB"| EC2
    EC2 -->|"saída nas portas 80 e 443"| NAT
    NAT --> IGW["Internet Gateway"]
    VOCE["Administrador"] -->|"SSM Session Manager"| SSM["Serviço SSM da AWS"]
    EC2 -->|"o servidor inicia a conexão"| SSM
```

O visitante fala só com o balanceador. O servidor não tem IP público: ele **inicia** conexões para fora (atualizações e SSM) pelo NAT, mas ninguém de fora consegue iniciar uma conexão com ele.

## Evidências

**1. A página chega pelo balanceador (o navegador marca "não seguro": só HTTP, limitação documentada abaixo):**

![Página via ALB](docs/pagina-via-alb.png)

**2. O servidor passa no teste de saúde do target group:**

![Target group saudável](docs/target-group-healthy.png)

**3. O servidor não tem endereço IP público (a consulta volta vazia):**

![Sem IP público](docs/sem-ip-publico.png)

**4. Acesso pelo SSM, sem SSH e sem porta aberta, com os testes dentro do servidor:**

![Sessão SSM](docs/sessao-ssm.png)

- `curl localhost` devolve a página: o Apache foi instalado, o que prova que o NAT deu saída ao gerenciador de pacotes.
- `systemctl is-active httpd` responde `active`.
- `curl https://checkip.amazonaws.com` devolve o IP do **NAT**, e não do servidor: a saída passa por ele.
- A consulta aos metadados sem token retorna `401`: o IMDSv2 é obrigatório.

**5. O security group do servidor aceita tráfego apenas do security group do ALB:**

![Security group do servidor](docs/sg-servidor.png)

**6. Execução do Terraform:**

![Terraform apply](docs/terraform-apply.png)

```text
Apply complete! Resources: 22 added, 0 changed, 0 destroyed.
```

## O que foi criado (22 recursos)

| Grupo | Recursos |
|---|---|
| **Rede (12)** | VPC, Internet Gateway, 2 sub-redes públicas, 1 sub-rede privada, IP do NAT, NAT Gateway, 2 tabelas de rotas e 3 associações |
| **Acesso por SSM (3)** | Função IAM, anexo da política `AmazonSSMManagedInstanceCore` e instance profile |
| **Firewalls (2)** | Security group do ALB e do servidor |
| **Servidor (1)** | EC2 `t3.micro` com Amazon Linux 2023, disco criptografado e IMDSv2 obrigatório |
| **Balanceador (4)** | ALB, target group, associação do servidor e listener |

## Decisões e trade-offs

| Decisão | Por quê | Alternativa | O que perdi |
|---|---|---|---|
| **Servidor em sub-rede privada, sem IP público** | Não é alcançável diretamente da internet | Sub-rede pública, como no projeto anterior | Precisa de NAT para sair, o que custa por hora |
| **NAT Gateway** | Um recurso só dá saída às atualizações e ao SSM | VPC endpoints (SSM, mensagens e S3) | Os endpoints tiram a internet do caminho, mas são vários recursos e também cobram por hora. O NAT é mais simples de entender e depurar |
| **Um NAT só** | Reduz o custo | Um NAT por zona | Se a zona do NAT cair, o servidor perde a saída |
| **NAT na mesma zona do servidor** | Evita tráfego entre zonas, que é cobrado | NAT em outra zona | Nenhum |
| **Duas sub-redes públicas** | O ALB exige no mínimo duas zonas | Uma só | O ALB não aceitaria |
| **Servidor aceita só o security group do ALB** | A regra aponta para o **grupo**, e não para um IP, e continua válida se o ALB mudar | Liberar `0.0.0.0/0` | Nenhum |
| **Saída do ALB limitada à VPC, porta 80** | Referências cruzadas entre os dois security groups gerariam dependência circular no Terraform | Regras separadas como recursos próprios, que quebram o ciclo | A saída cobre a VPC inteira, e não só o servidor |
| **Saída do servidor só nas portas 80 e 443** | É o que o SSM e o gerenciador de pacotes precisam | Liberar todo o tráfego de saída | Restringe portas, mas não destinos |
| **SSM em vez de SSH** | Sem porta aberta, sem chaves para vazar e com registro das sessões | SSH restrito ao meu IP | Depende da função IAM e da saída pelo NAT |
| **Política gerenciada do SSM** | A AWS a mantém atualizada | Política própria com as ações exatas | Pode conceder um pouco mais que o estritamente necessário |
| **`depends_on` no NAT e na rota privada** | Sem saída para a internet, a instalação do Apache falha em silêncio | Deixar o Terraform decidir a ordem | Uma dependência explícita a mais |
| **IMDSv2 obrigatório e disco criptografado** | Protege os metadados contra SSRF e os dados em repouso | Padrões antigos | Nenhum relevante |
| **`drop_invalid_header_fields` no ALB** | Descarta requisições malformadas | Padrão | Nenhum relevante |
| **Proteção contra exclusão desligada** | Precisava destruir o ambiente no fim da sessão | Proteção ligada, como em produção | Um `destroy` descuidado apagaria o ALB |
| **Só HTTP** | Sem domínio, não há certificado | HTTPS com ACM e domínio | O navegador marca "não seguro" |

## Limitações conhecidas

- **Só HTTP.** Em produção o ALB teria HTTPS, com certificado do ACM.
- **Sem alta disponibilidade:** um servidor e um NAT. O ALB está em duas zonas, mas tem um único destino.
- **A saída do servidor não restringe destinos.** O security group limita portas, e não endereços. Se o servidor fosse comprometido, a saída seria um caminho possível.
- **Sem logs de acesso do ALB nem WAF.**
- **A sessão de teste do SSM foi feita no console como usuário root.** O ideal é um usuário IAM com MFA, e a root fica reservada a emergências.

## Custo

Este foi o projeto mais caro da trilha, porque dois recursos cobram **por hora** desde a criação: o NAT Gateway (cerca de US$ 0,045 por hora mais o tráfego processado) e o ALB (cerca de US$ 0,0225 por hora mais a capacidade usada), com cada hora parcial do ALB cobrada como cheia. Minha conta não tinha créditos, então o custo foi cobrado no cartão. A sessão durou cerca de 20 minutos, do `apply` ao `destroy`. O valor apurado em **Billing → Bills** ainda não foi processado pela AWS (a atualização leva cerca de 24 horas) e será registrado aqui. Para referência, todo o mês de novembro, com os servidores EC2 dos projetos anteriores, somou **US$ 0,14**. Confira os preços atuais na página oficial da AWS.

## Tecnologias

- AWS: VPC, NAT Gateway, Application Load Balancer, EC2, IAM, Systems Manager (Session Manager)
- Terraform (provider `aws`)
- Amazon Linux 2023 e Apache
- Git e GitHub

## Como reproduzir

Pré-requisitos: conta AWS, AWS CLI e Terraform instalados, e um usuário IAM configurado no CLI.

```bash
git clone https://github.com/coutolucasdev/aws-private-server-alb-ssm-terraform.git
cd aws-private-server-alb-ssm-terraform

# Confirme a conta antes de criar recursos
aws sts get-caller-identity

terraform init
terraform plan
terraform apply
```

1. Espere de 3 a 6 minutos pelo `apply` (o NAT e o ALB demoram mais).
2. No console, em **EC2 → Target Groups**, espere o servidor ficar `healthy`.
3. Abra a `url_do_alb` com `http://`.
4. Para entrar no servidor: **EC2 → Instances → Connect → Session Manager**.

**Atenção:** o NAT e o ALB cobram por hora enquanto existirem. Faça os testes e rode `terraform destroy` na mesma sessão.

## Como remover tudo

```bash
terraform destroy
```

Depois, confirme que nada sobrou: NAT Gateways, load balancers e instâncias devem retornar listas vazias nas consultas do CLI.

## O que aprendi

Aprendi que o servidor privado não é isolado do mundo, e sim isolado de quem **inicia** conexões com ele: o NAT permite a saída, e o security group com referência ao grupo do ALB garante que só o balanceador chega até ele. Também vi na prática o custo de uma arquitetura de produção, já que NAT e ALB cobram por hora, e como isso muda a forma de trabalhar: sessões curtas e `destroy` logo depois. Por fim, o SSM me mostrou que dá para administrar um servidor sem SSH e sem chaves, e a conferência com o meu próprio script de auditoria me fez notar que ele ainda não cobre NAT e load balancers, o que virou próximo passo.

## Próximos passos

- HTTPS no ALB (ACM e domínio) ou CloudFront na frente
- VPC endpoints no lugar do NAT, para comparar custo e segurança
- Restringir a saída do servidor por destino
- Alta disponibilidade: Auto Scaling em duas zonas
- Logs de acesso do ALB e WAF
- Evoluir o script de auditoria para detectar NAT Gateways e load balancers esquecidos

## Autor

Lucas Couto | AWS Certified Cloud Practitioner
[LinkedIn](https://www.linkedin.com/in/lucascoutoaraujo)