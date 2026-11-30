terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

data "aws_availability_zones" "disponiveis" {
  state = "available"
}

locals {
  nome             = "privado"
  azs              = slice(data.aws_availability_zones.disponiveis.names, 0, 2)
  subnets_publicas = ["10.0.1.0/24", "10.0.2.0/24"]
  subnet_privada   = "10.0.11.0/24"
}

# 1. A rede
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${local.nome}-vpc" }
}

# 2. A portaria para a internet
resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${local.nome}-igw" }
}

# 3. Sub-redes públicas (o ALB exige duas zonas)
resource "aws_subnet" "publica" {
  count                   = 2
  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.subnets_publicas[count.index]
  availability_zone       = local.azs[count.index]
  map_public_ip_on_launch = true

  tags = { Name = "${local.nome}-publica-${count.index + 1}" }
}

# 4. Sub-rede privada (onde o servidor vai ficar, na mesma zona do NAT)
resource "aws_subnet" "privada" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.subnet_privada
  availability_zone       = local.azs[0]
  map_public_ip_on_launch = false

  tags = { Name = "${local.nome}-privada" }
}

# 5. NAT Gateway: permite que o servidor privado SAIA para a internet
resource "aws_eip" "nat" {
  domain = "vpc"

  tags = { Name = "${local.nome}-nat-eip" }
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.publica[0].id

  tags = { Name = "${local.nome}-nat" }

  depends_on = [aws_internet_gateway.main]
}

# 6. Rotas públicas: saída pela portaria
resource "aws_route_table" "publica" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "${local.nome}-rotas-publicas" }
}

resource "aws_route_table_association" "publica" {
  count          = 2
  subnet_id      = aws_subnet.publica[count.index].id
  route_table_id = aws_route_table.publica.id
}

# 7. Rotas privadas: a saída vai pelo NAT, e ninguém de fora entra
resource "aws_route_table" "privada" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }

  tags = { Name = "${local.nome}-rotas-privadas" }
}

resource "aws_route_table_association" "privada" {
  subnet_id      = aws_subnet.privada.id
  route_table_id = aws_route_table.privada.id
}

# 8. Função IAM: permite que o servidor seja acessado pelo SSM (sem SSH)
data "aws_iam_policy_document" "assume_ec2" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ssm" {
  name               = "${local.nome}-ssm-role"
  assume_role_policy = data.aws_iam_policy_document.assume_ec2.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ssm" {
  name = "${local.nome}-ssm-profile"
  role = aws_iam_role.ssm.name
}

# 9. Security group do ALB: recebe visitantes na porta 80
resource "aws_security_group" "alb" {
  name        = "${local.nome}-alb-sg"
  description = "Permite HTTP de entrada no balanceador"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "HTTP da internet"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Somente para dentro da VPC, na porta 80"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  tags = { Name = "${local.nome}-alb-sg" }
}

# 10. Security group do servidor: aceita tráfego SOMENTE do ALB
resource "aws_security_group" "servidor" {
  name        = "${local.nome}-servidor-sg"
  description = "Permite HTTP apenas vindo do balanceador"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "HTTP somente do ALB"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    description = "HTTPS para atualizacoes e SSM"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "HTTP para repositorios de pacotes"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.nome}-servidor-sg" }
}

# 11. Imagem mais recente do Amazon Linux 2023
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023*-x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# 12. O servidor: em sub-rede privada, sem IP público
resource "aws_instance" "web" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.privada.id
  vpc_security_group_ids      = [aws_security_group.servidor.id]
  iam_instance_profile        = aws_iam_instance_profile.ssm.name
  associate_public_ip_address = false

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
    encrypted   = true
  }

  user_data = <<-EOF
    #!/bin/bash
    dnf install -y httpd
    systemctl enable --now httpd
    cat > /var/www/html/index.html <<'HTML'
    <!DOCTYPE html>
    <html lang="pt-BR">
    <head><meta charset="UTF-8"><title>Servidor privado</title></head>
    <body style="font-family: sans-serif; max-width: 600px; margin: 60px auto;">
      <h1>Servidor em sub-rede privada</h1>
      <p>Você chegou aqui pelo Application Load Balancer. O servidor não tem IP público.</p>
    </body>
    </html>
    HTML
  EOF

  user_data_replace_on_change = true

  # O script precisa de saída para a internet para instalar o Apache
  depends_on = [
    aws_nat_gateway.main,
    aws_route_table_association.privada,
  ]

  tags = { Name = "${local.nome}-servidor" }
}
# 13. O balanceador de carga (ALB), nas duas sub-redes públicas
resource "aws_lb" "main" {
  name                       = "${local.nome}-alb"
  load_balancer_type         = "application"
  internal                   = false
  security_groups            = [aws_security_group.alb.id]
  subnets                    = aws_subnet.publica[*].id
  drop_invalid_header_fields = true
  enable_deletion_protection = false

  tags = { Name = "${local.nome}-alb" }
}

# 14. Target group: a lista de servidores e o teste de saúde
resource "aws_lb_target_group" "web" {
  name        = "${local.nome}-tg"
  port        = 80
  protocol    = "HTTP"
  target_type = "instance"
  vpc_id      = aws_vpc.main.id

  health_check {
    path                = "/"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "${local.nome}-tg" }
}

# 15. Liga o servidor ao target group
resource "aws_lb_target_group_attachment" "web" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.web.id
  port             = 80
}

# 16. Listener: escuta a porta 80 e encaminha ao target group
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

output "url_do_alb" {
  value = "http://${aws_lb.main.dns_name}"
}

output "id_do_servidor" {
  value = aws_instance.web.id
}
