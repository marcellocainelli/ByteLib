unit Cloud.R2.Fotos;

{ Sincroniza as fotos dos produtos com o Cloudflare R2 e grava os links públicos
  em PRODUTOS_FOTOS_URL. Regras FOTO-RN-xx em specs/features/fotos-r2.md. }

interface

uses
  System.SysUtils,
  Database.Connection,
  Sync.Context,
  Cloud.R2.Client;

type
  TSincronizadorFotosR2 = class
  strict private
    type
      TFormatoImagem = record
        Extensao: string;
        ContentType: string;
      end;
    const
      TAMANHO_VERSAO = 12;
    var
      FContexto: TSyncContext;
      FConfiguracao: TConfiguracaoR2;
    class function IdentificarFormato(const AImagem: TBytes; out AFormato: TFormatoImagem): Boolean; static;
    class function Versao(const AImagem: TBytes): string; static;
  public
    constructor Create(AContexto: TSyncContext; const AConfiguracao: TConfiguracaoR2);

    /// <summary>FOTO-RN-02: True se a sincronização deve rodar (avisa no log se estiver incompleta).</summary>
    class function DeveExecutar(ABanco: TDatabase; out AConfiguracao: TConfiguracaoR2): Boolean; static;

    procedure Executar;
  end;

implementation

uses
  System.Hash,
  FireDAC.Comp.Client,
  App.Log,
  Http.Client,
  Repository.Fotos,
  Repository.ConfigR2;

constructor TSincronizadorFotosR2.Create(AContexto: TSyncContext; const AConfiguracao: TConfiguracaoR2);
begin
  inherited Create;
  FContexto := AContexto;
  FConfiguracao := AConfiguracao;
end;

class function TSincronizadorFotosR2.DeveExecutar(ABanco: TDatabase;
  out AConfiguracao: TConfiguracaoR2): Boolean;
var
  LRepositorio: TConfigR2Repository;
  LIlegiveis: Boolean;
begin
  LRepositorio := TConfigR2Repository.Create(ABanco);
  try
    AConfiguracao := LRepositorio.Carregar(LIlegiveis);
  finally
    LRepositorio.Free;
  end;
  Result := False;
  if not AConfiguracao.Habilitado then
    Exit;
  if LIlegiveis then
  begin
    TAppLog.Aviso('Fotos na nuvem: as credenciais do R2 gravadas no banco não puderam ser abertas. ' +
      'Abra Configurações > Fotos na nuvem e informe-as de novo.');
    Exit;
  end;
  if not AConfiguracao.Completa then
  begin
    TAppLog.Aviso('Fotos na nuvem: configuração do R2 incompleta. Abra Configurações > Fotos na nuvem.');
    Exit;
  end;
  Result := True;
end;

class function TSincronizadorFotosR2.IdentificarFormato(const AImagem: TBytes;
  out AFormato: TFormatoImagem): Boolean;

  function ComecaCom(const ABytes: array of Byte; AInicio: Integer = 0): Boolean;
  var
    LIndice: Integer;
  begin
    Result := Length(AImagem) >= AInicio + Length(ABytes);
    if Result then
      for LIndice := 0 to High(ABytes) do
        if AImagem[AInicio + LIndice] <> ABytes[LIndice] then
          Exit(False);
  end;

  procedure Definir(const AExtensao, AContentType: string);
  begin
    AFormato.Extensao := AExtensao;
    AFormato.ContentType := AContentType;
  end;

begin
  // FOTO-RN-05: o formato vem do conteúdo, não de um nome de arquivo.
  Result := True;
  if ComecaCom([$FF, $D8, $FF]) then
    Definir('jpg', 'image/jpeg')
  else if ComecaCom([$89, $50, $4E, $47, $0D, $0A, $1A, $0A]) then
    Definir('png', 'image/png')
  else if ComecaCom([$47, $49, $46, $38]) then                         // GIF8
    Definir('gif', 'image/gif')
  else if ComecaCom([$52, $49, $46, $46]) and ComecaCom([$57, $45, $42, $50], 8) then // RIFF....WEBP
    Definir('webp', 'image/webp')
  else
    Result := False;
end;

class function TSincronizadorFotosR2.Versao(const AImagem: TBytes): string;
var
  LHash: THashMD5;
begin
  // FOTO-RN-06: muda sempre que a imagem muda.
  LHash := THashMD5.Create;
  LHash.Update(AImagem);
  Result := Copy(LowerCase(LHash.HashAsString), 1, TAMANHO_VERSAO);
end;

procedure TSincronizadorFotosR2.Executar;
var
  LRepositorio: TFotosRepository;
  LConfigRepositorio: TConfigR2Repository;
  LCliente: TR2Client;
  LFotos: TFDQuery;
  LInicio, LUltimaSincronizacao: TDateTime;
  LCnpj, LChave, LUrl, LMarcador: string;
  LIdFoto, LCodProd: Integer;
  LImagem: TBytes;
  LFormato: TFormatoImagem;
  LEnviadas, LSemAlteracao, LIgnoradas, LFalhas: Integer;
begin
  LInicio := Date;
  LEnviadas := 0;
  LSemAlteracao := 0;
  LIgnoradas := 0;
  LFalhas := 0;

  LRepositorio := TFotosRepository.Create(FContexto.Banco);
  LConfigRepositorio := TConfigR2Repository.Create(FContexto.Banco);
  LCliente := TR2Client.Create(FConfiguracao,
    procedure(AMilissegundos: Integer)
    begin
      FContexto.Aguardar(AMilissegundos);
    end);
  try
    // FOTO-RN-03
    LCnpj := LRepositorio.CnpjDaFilial(FContexto.Configuracao.ByteFilial);
    if LCnpj = '' then
      raise Exception.CreateFmt('A filial %d não tem CNPJ cadastrado; ele é usado como pasta das fotos.',
        [FContexto.Configuracao.ByteFilial]);

    LUltimaSincronizacao := LConfigRepositorio.UltimaSincronizacao;

    // FOTO-RN-04
    LFotos := LRepositorio.FotosParaEnviar(LCnpj, LUltimaSincronizacao);
    try
      while not LFotos.Eof do
      begin
        FContexto.VerificarCancelamento;
        LIdFoto := LFotos.FieldByName('id').AsInteger;
        LCodProd := LFotos.FieldByName('codigo').AsInteger;
        try
          LImagem := LRepositorio.Imagem(LIdFoto);
          if Length(LImagem) = 0 then
            Inc(LIgnoradas)   // apagada depois da consulta
          else if not IdentificarFormato(LImagem, LFormato) then
          begin
            Inc(LIgnoradas);
            TAppLog.Aviso(Format('Fotos na nuvem: a foto %d do produto %d não é JPEG, PNG, GIF nem WEBP ' +
              'e não foi enviada.', [LIdFoto, LCodProd]));
          end
          else
          begin
            // FOTO-RN-05 / 06 / 07
            LChave := Format('%s/%d/%d.%s', [LCnpj, LCodProd, LIdFoto, LFormato.Extensao]);
            LUrl := LCliente.UrlPublica(LChave) + '?v=' + Versao(LImagem);
            if SameText(LFotos.FieldByName('url_atual').AsString, LUrl) then
              Inc(LSemAlteracao)
            else
            begin
              LCliente.Enviar(LChave, LImagem, LFormato.ContentType);
              // FOTO-RN-08
              LMarcador := TFotosRepository.Marcador(LCnpj, LCodProd, LIdFoto);
              LRepositorio.GravarUrl(LCodProd, LMarcador, LUrl);
              Inc(LEnviadas);
            end;
          end;
        except
          on E: EOperacaoCancelada do
            raise;
          on E: Exception do
          begin
            // FOTO-RN-09: registra e segue com as próximas.
            Inc(LFalhas);
            TAppLog.Erro(Format('Fotos na nuvem: foto %d do produto %d', [LIdFoto, LCodProd]), E);
          end;
        end;
        LFotos.Next;
      end;
    finally
      LFotos.Free;
    end;
    if LFalhas = 0 then
      LConfigRepositorio.GravarUltimaSincronizacao(LInicio);
  finally
    LCliente.Free;
    LConfigRepositorio.Free;
    LRepositorio.Free;
  end;

  if LEnviadas + LFalhas + LIgnoradas > 0 then
    TAppLog.Info(Format('Fotos na nuvem: %d enviada(s), %d sem alteração, %d ignorada(s), %d com falha.',
      [LEnviadas, LSemAlteracao, LIgnoradas, LFalhas]));

  if LFalhas > 0 then
    raise Exception.CreateFmt('%d foto(s) não foram enviadas; serão tentadas de novo no próximo ciclo.', [LFalhas]);
end;

end.
