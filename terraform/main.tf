terraform {
  required_version = ">= 1.5.0"
  required_providers {
    yandex = { source = "yandex-cloud/yandex" }
    local  = { source = "hashicorp/local" }
  }
}

# куда ходить и в какой контекст. Значения идут из tfvars через переменные, а аутентификация через YC_TOKEN

provider "yandex" {
  cloud_id  = var.cloud_id
  folder_id = var.folder_id
  zone      = var.zone
}

# указываем тип переменых и зону для подсети и ВМ

variable "cloud_id" { type = string }
variable "folder_id" { type = string }
variable "zone" { default = "ru-central1-a" }
variable "admin_cidrs" {
  type        = list(string)
  description = "Адреса, которым разрешены SSH и 6443"
}

# задаем роли нашим ВМ

locals {
  nodes = {
    k3s-master   = { role = "master", preemptible = false, core_fraction = 50 }
    k3s-worker-1 = { role = "worker", preemptible = true, core_fraction = 20 }
    k3s-worker-2 = { role = "worker", preemptible = true, core_fraction = 20 }
  }
}


# задаем образ системы и ниже создаем ресурсы по типу сеть, подсеть, группуБ
data "yandex_compute_image" "ubuntu" {
  family = "ubuntu-2404-lts"
}

resource "yandex_vpc_network" "itmo-net" {
  name = "diplom-vpc"
}

resource "yandex_vpc_subnet" "itmo-subnet" {
  name           = "diplom-subnet"
  zone           = var.zone
  network_id     = yandex_vpc_network.itmo-net.id
  v4_cidr_blocks = ["10.10.0.0/24"]
}

resource "yandex_vpc_security_group" "sg" {
  name       = "diplom-k3s-sg"
  network_id = yandex_vpc_network.itmo-net.id

  # SSH только с моих айпи
  ingress {
    protocol       = "TCP"
    description    = "SSH"
    v4_cidr_blocks = var.admin_cidrs
    port           = 22
  }

  # kubectl с локальной машины, только с адресов админа.
  # Ноды ходят к API по приватной сети, их это правило не касается
  ingress {
    protocol       = "TCP"
    description    = "k8s API"
    v4_cidr_blocks = var.admin_cidrs
    port           = 6443
  }

  # ingress контроллер Траефик в к3с (открыт в мир для веб-прилок)
  ingress {
    protocol       = "TCP"
    description    = "HTTP"
    v4_cidr_blocks = ["0.0.0.0/0"]
    port           = 80
  }
  ingress {
    protocol       = "TCP"
    description    = "HTTPS"
    v4_cidr_blocks = ["0.0.0.0/0"]
    port           = 443
  }

  # весь трафик внутри подсети
  ingress {
    protocol       = "ANY"
    description    = "infra-cluster"
    v4_cidr_blocks = ["10.10.0.0/24"]
  }

  # исходящий трафик разрешен весь
  egress {
    protocol       = "ANY"
    description    = "all out"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_address" "master" {
  name = "diplom-master-ip"
  external_ipv4_address {
    zone_id = var.zone
  }
}

# задаем параметры для наших нод ну и ниже там указываем какую сеть юзать

resource "yandex_compute_instance" "node" {
  for_each    = local.nodes
  name        = each.key
  hostname    = each.key
  platform_id = "standard-v3"
  zone        = var.zone
  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image_id]
  }

  resources {
    cores         = 2
    memory        = 4
    core_fraction = each.value.core_fraction
  }

  scheduling_policy {
    preemptible = each.value.preemptible
  }

  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      size     = 20
      type     = "network-ssd"
    }
  }

  network_interface {
    subnet_id          = yandex_vpc_subnet.itmo-subnet.id
    nat                = true
    nat_ip_address     = each.value.role == "master" ? yandex_vpc_address.master.external_ipv4_address[0].address : null
    security_group_ids = [yandex_vpc_security_group.sg.id]
  }

  metadata = {
    ssh-keys = "ubuntu:${file(pathexpand("~/.ssh/diplom.pub"))}"
  }
}


# создается инвентарь файл на основе наших ВМ
locals {
  inv_line = {
    for k, n in yandex_compute_instance.node :
    k => "${k} ansible_host=${local.nodes[k].role == "master" ? n.network_interface[0].nat_ip_address : n.network_interface[0].ip_address} private_ip=${n.network_interface[0].ip_address}"
  }
}

resource "local_file" "inventory" {
  filename        = "${path.module}/../ansible/inventory/hosts.ini"
  file_permission = "0644"
  content = join("\n", concat(
    ["[master]"],
    [for k, v in local.inv_line : v if local.nodes[k].role == "master"],
    ["", "[workers]"],
    [for k, v in local.inv_line : v if local.nodes[k].role == "worker"],
    ["", "[k3s_cluster:children]", "master", "workers",
    "", "[all:vars]", "ansible_user=ubuntu", ""]
  ))
}

output "master_ip" {
  value = yandex_vpc_address.master.external_ipv4_address[0].address
}