-- Pendaftaran online SMP Mawaddah Bilingual School (MBS)
-- Jalankan SEKALI di proyek Supabase situs: SQL Editor -> New query -> tempel -> Run.
-- Pola keamanan sama dengan STAM:
--   * Publik (anon) hanya bisa memanggil fungsi daftar_mbs() dan mengunggah berkas; tidak bisa membaca data.
--   * Staf portal bisa membaca; admin/panitia bisa mengubah status, hasil seleksi, dan catatan.

-- ========== 1. TABEL PENDAFTAR ==========
create sequence if not exists public.pendaftar_mbs_seq;

create table if not exists public.pendaftar_mbs (
  id uuid primary key default gen_random_uuid(),
  nomor text unique not null,
  created_at timestamptz not null default now(),
  status text not null default 'Baru' check (status in ('Baru','Administrasi','Lulus Administrasi','Tidak Lulus')),
  hasil_seleksi text check (hasil_seleksi in ('Diterima','Tidak Diterima')),
  catatan_panitia text,
  program text not null check (program in ('Boarding','Non-Boarding')),
  nama_lengkap text not null,
  nama_panggilan text,
  tempat_lahir text not null,
  tanggal_lahir date not null,
  jenis_kelamin text not null,
  nisn text,
  nik text not null,
  nomor_kk text not null,
  anak_ke text,
  alamat text not null,
  desa text, kecamatan text, kota text not null, provinsi text not null, kode_pos text,
  whatsapp text not null,           -- nomor utama orang tua/wali yang dihubungi panitia
  email text,
  asal_sekolah jsonb not null default '{}'::jsonb,
  kemampuan jsonb not null default '{}'::jsonb,
  orang_tua jsonb not null default '{}'::jsonb,
  motivasi jsonb not null default '{}'::jsonb,
  kesehatan text,
  komitmen_setuju boolean not null,
  dokumen jsonb not null default '[]'::jsonb,
  berkas jsonb not null default '{}'::jsonb,
  pernyataan_setuju boolean not null
);
alter table public.pendaftar_mbs enable row level security;
revoke all on public.pendaftar_mbs from anon, authenticated;
revoke all on sequence public.pendaftar_mbs_seq from anon, authenticated;

grant select on public.pendaftar_mbs to authenticated;
grant update (status, hasil_seleksi, catatan_panitia) on public.pendaftar_mbs to authenticated;
drop policy if exists pendaftar_mbs_baca on public.pendaftar_mbs;
drop policy if exists pendaftar_mbs_ubah on public.pendaftar_mbs;
create policy pendaftar_mbs_baca on public.pendaftar_mbs for select to authenticated
  using (public.portal_peran() is not null);
create policy pendaftar_mbs_ubah on public.pendaftar_mbs for update to authenticated
  using (public.portal_peran() in ('admin','panitia')) with check (public.portal_peran() in ('admin','panitia'));

-- ========== 2. BERKAS (bucket privat "berkas-mbs", maks 2 MB, JPG/PNG/PDF) ==========
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('berkas-mbs', 'berkas-mbs', false, 2097152, array['image/jpeg','image/png','application/pdf'])
on conflict (id) do update
  set public = false, file_size_limit = 2097152, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists berkas_mbs_unggah on storage.objects;
drop policy if exists berkas_mbs_staf_baca on storage.objects;

create policy berkas_mbs_unggah on storage.objects for insert to anon
  with check (bucket_id = 'berkas-mbs'
    and name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/(akta|kk|pasfoto|rapor|ktp_ortu|lainnya)\.(jpg|png|pdf)$');

create policy berkas_mbs_staf_baca on storage.objects for select to authenticated
  using (bucket_id = 'berkas-mbs' and public.portal_peran() is not null);

-- ========== 3. FUNGSI PENDAFTARAN (dipanggil formulir /daftar-smp-mbs/) ==========
create or replace function public.daftar_mbs(p jsonb)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_nomor text;
  v_nik text := regexp_replace(coalesce(p->>'nik',''), '\D', '', 'g');
  v_kk text := regexp_replace(coalesce(p->>'nomor_kk',''), '\D', '', 'g');
  v_nisn text := nullif(regexp_replace(coalesce(p->>'nisn',''), '\D', '', 'g'), '');
  v_wa text := regexp_replace(coalesce(p->>'whatsapp',''), '[^0-9+]', '', 'g');
  v_berkas jsonb := coalesce(p->'berkas','{}'::jsonb);
begin
  if coalesce(p->>'website','') <> '' then
    return 'MBS-2027/0000';
  end if;
  if coalesce(p->>'program','') not in ('Boarding','Non-Boarding') then raise exception 'Pilih program Boarding atau Non-Boarding'; end if;
  if length(trim(coalesce(p->>'nama_lengkap',''))) < 3 then raise exception 'Nama lengkap wajib diisi'; end if;
  if length(v_nik) <> 16 then raise exception 'NIK harus 16 digit'; end if;
  if length(v_kk) <> 16 then raise exception 'Nomor KK harus 16 digit'; end if;
  if v_nisn is not null and length(v_nisn) <> 10 then raise exception 'NISN harus 10 digit'; end if;
  if length(v_wa) < 9 then raise exception 'Nomor WhatsApp tidak valid'; end if;
  if coalesce((p->>'komitmen_setuju')::boolean,false) is not true or coalesce((p->>'pernyataan_setuju')::boolean,false) is not true then
    raise exception 'Komitmen dan pernyataan harus disetujui';
  end if;
  if jsonb_typeof(v_berkas) <> 'object' then raise exception 'Data berkas tidak valid'; end if;
  if exists (select 1 from jsonb_each_text(v_berkas) e
            where e.key !~ '^(akta|kk|pasfoto|rapor|ktp_ortu|lainnya)$'
               or e.value !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[a-z_]+\.(jpg|png|pdf)$') then
    raise exception 'Data berkas tidak valid';
  end if;
  if exists (select 1 from public.pendaftar_mbs where nik = v_nik) then
    raise exception 'NIK ini sudah terdaftar';
  end if;
  v_nomor := 'MBS-2027/' || lpad(nextval('public.pendaftar_mbs_seq')::text, 4, '0');
  insert into public.pendaftar_mbs (nomor, program, nama_lengkap, nama_panggilan, tempat_lahir, tanggal_lahir, jenis_kelamin, nisn, nik, nomor_kk,
    anak_ke, alamat, desa, kecamatan, kota, provinsi, kode_pos, whatsapp, email, asal_sekolah, kemampuan, orang_tua, motivasi, kesehatan,
    komitmen_setuju, dokumen, berkas, pernyataan_setuju)
  values (v_nomor, p->>'program', trim(p->>'nama_lengkap'), nullif(trim(p->>'nama_panggilan'),''), trim(p->>'tempat_lahir'), (p->>'tanggal_lahir')::date,
    p->>'jenis_kelamin', v_nisn, v_nik, v_kk, nullif(trim(p->>'anak_ke'),''), trim(p->>'alamat'), nullif(trim(p->>'desa'),''), nullif(trim(p->>'kecamatan'),''),
    trim(p->>'kota'), trim(p->>'provinsi'), nullif(trim(p->>'kode_pos'),''), v_wa, nullif(trim(p->>'email'),''),
    coalesce(p->'asal_sekolah','{}'::jsonb), coalesce(p->'kemampuan','{}'::jsonb), coalesce(p->'orang_tua','{}'::jsonb),
    coalesce(p->'motivasi','{}'::jsonb), nullif(trim(p->>'kesehatan'),''), true, coalesce(p->'dokumen','[]'::jsonb), v_berkas, true);
  return v_nomor;
end $$;
revoke all on function public.daftar_mbs(jsonb) from public;
grant execute on function public.daftar_mbs(jsonb) to anon;
